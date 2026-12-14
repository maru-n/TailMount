import Common
import FileProvider
import Foundation
import Ignore
import SwiftData
import SwiftRussh

private let logger = Logger(category: "Session")

package actor Session {
    package typealias Provider =
        @Sendable (ConnectionConfig, @escaping ConnectionLostHandler)
        async throws(ConnectionError) -> Session
    package typealias Signal = @Sendable () async -> Void
    package typealias ConnectionLostHandler =
        @Sendable (ConnectionError) async -> Void
    package typealias IdleTimeProvider = @Sendable () -> Duration
    package typealias Evictor =
        @Sendable (NSFileProviderItemIdentifier) async throws -> Void

    private let config: ConnectionConfig
    private let ssh: SSHClient
    private let sftp: SFTPClient
    private let db: DomainDB
    private let groupUrl: URL
    private let changesDetectedHandler: Signal
    private let ignoreRulesChangedHandler: Signal
    private let connectionLostHandler: ConnectionLostHandler
    private let idleTimeProvider: IdleTimeProvider
    private let materializedItems: MaterializedSet.EnumeratorProvider
    private let evictItem: Evictor
    private let transfers: Transfers<ContinuousClock>
    private let events: Events<ContinuousClock>

    nonisolated private let log: Events<ContinuousClock>.Logger
    nonisolated private let fileLog: Events<ContinuousClock>.Logger

    private lazy var cache = FileCache(read: read)
    private lazy var ignores = Ignores(filenames: ignoreFilenames)
    private lazy var materialized = MaterializedSet(
        enumerator: materializedItems,
        changed: { [weak self] added, removed in
            await self?.materializedChanged(added: added, removed: removed)
        }
    )

    private(set) var ignoreFilenames: [String]
    private var watched: Set<NSFileProviderItemIdentifier> = []
    private let schedule: PollSchedule
    private var pollTask: Task<Void, Never>?
    private(set) var reconcileTask: Task<[Change], any Error>?
    private let gate = ReconcileGate()
    // Each move looks up its paths after earlier moves have finished, so it
    // can't use a path an earlier move just changed.
    private let moves = AsyncLock()
    private var changes: [(UInt64, [Change])] = []
    private(set) var anchor: UInt64 = 0

    var limits: Limits {
        Limits(
            maxReadLength: UInt64(sftp.limits.maxReadLength),
            maxWriteLength: UInt64(sftp.limits.maxWriteLength)
        )
    }

    var outstanding: Int { gate.operations }

    static func provider(
        domainDb: DomainDB,
        groupUrl: URL,
        signalChanges: @escaping DomainRegistry.DomainSignal,
        retryIgnored: @escaping DomainRegistry.DomainSignal,
        materializedItems: @escaping DomainRegistry.MaterializedEnumerator,
        evictItem: @escaping DomainRegistry.ItemEvictor,
        transfers: Transfers<ContinuousClock>,
        events: Events<ContinuousClock>
    ) -> Provider {
        { config, handler in
            let (ssh, sftp) = try await SSHClient.connect(config: config)
            let session = Session(
                config: config,
                ssh: ssh,
                sftp: sftp,
                db: domainDb,
                groupUrl: groupUrl,
                changesDetectedHandler: { await signalChanges(config) },
                ignoreRulesChangedHandler: { await retryIgnored(config) },
                connectionLostHandler: handler,
                idleTimeProvider: SystemIdle.duration,
                materializedItems: { try materializedItems(config) },
                evictItem: { try await evictItem(config, $0) },
                transfers: transfers,
                events: events
            )
            if !config.onDemand { await session.removeStaleUploads() }
            return session
        }
    }

    init(
        config: ConnectionConfig,
        ssh: SSHClient,
        sftp: SFTPClient,
        db: DomainDB,
        groupUrl: URL = SSHadow.groupUrl,
        changesDetectedHandler: @escaping Signal,
        ignoreRulesChangedHandler: @escaping Signal,
        connectionLostHandler: @escaping ConnectionLostHandler,
        idleTimeProvider: @escaping IdleTimeProvider,
        materializedItems: @escaping MaterializedSet.EnumeratorProvider,
        evictItem: @escaping Evictor,
        transfers: Transfers<ContinuousClock>,
        events: Events<ContinuousClock>
    ) {
        self.config = config
        self.ignoreFilenames = config.ignoreFilenames
        self.schedule = PollSchedule(
            begin: ContinuousClock.now,
            settings: config.poll
        )
        self.ssh = ssh
        self.sftp = sftp
        self.db = db
        self.groupUrl = groupUrl
        self.changesDetectedHandler = changesDetectedHandler
        self.ignoreRulesChangedHandler = ignoreRulesChangedHandler
        self.connectionLostHandler = connectionLostHandler
        self.idleTimeProvider = idleTimeProvider
        self.materializedItems = materializedItems
        self.evictItem = evictItem
        self.transfers = transfers
        self.events = events

        let source = Event.Source(name: config.name, url: config.url)
        log = events.logger(for: .sync, source: source)
        fileLog = events.logger(for: .file, source: source)
        let dbConfig = db.modelContainer.configurations.first
        let dbPath = dbConfig?.url.path ?? "in-memory"
        logger.notice("SSH connected: \(config), DB: \(dbPath)")
    }
}

// MARK: - Lifecycle

extension Session {
    func close() async {
        await sftp.close()
        await ssh.close()

        logger.notice("SSH disconnected: \(config)")
    }

    func start() async {
        guard !config.onDemand else { return }
        await refreshMaterialized()
        await ignoreRulesChangedHandler()
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { break }
                do {
                    try await tick()
                } catch CoreError.serverUnreachable {
                    break
                } catch is CancellationError {
                    logger.debug("Poll interrupted")
                } catch {
                    logger.error("Poll error: \(error)")
                    log.warning("Sync failed", error: error)
                }
            }
            logger.info("Poll cancelled: \(config)")
        }
    }

    func tick() async throws {
        guard !gate.isBusy else { return }
        switch schedule.next(
            now: ContinuousClock.now,
            userIdle: idleTimeProvider()
        ) {
        case .pollAll:
            try await pollAll()
        case .pollWatched:
            try await pollWatched()
        case .wait:
            break
        }
    }

    func stop() {
        reconcileTask?.cancel()
        pollTask?.cancel()
        pollTask = nil
    }
}

// MARK: - Live Settings

extension Session {
    func update(from config: ConnectionConfig) async {
        guard !self.config.onDemand else { return }
        updatePoll(config.poll)
        await updateIgnoreFilenames(config.ignoreFilenames)
    }

    func updatePoll(_ newPoll: PollSettings?) {
        guard newPoll != schedule.settings else { return }
        schedule.update(settings: newPoll)
        logger.notice(
            "Poll updated: \(newPoll.map(String.init(describing:)) ?? "manual")"
        )
    }

    func updateIgnoreFilenames(_ filenames: [String]) async {
        guard filenames != ignoreFilenames else { return }
        ignoreFilenames = filenames
        ignores = Ignores(filenames: filenames)
        reconcileTask?.cancel()
        logger.notice("Ignore files changed: \(filenames)")
        fileLog.info(
            "Ignore files changed",
            detail: filenames.isEmpty
                ? "None" : filenames.joined(separator: ", ")
        )
        await ignoreRulesChangedHandler()
        schedule.requestPollAll(at: ContinuousClock.now)
    }
}

// MARK: - Lookups

extension Session {
    func name(
        of itemId: NSFileProviderItemIdentifier
    ) async throws -> String {
        try await db.name(of: itemId)
    }

    func child(
        of parentId: NSFileProviderItemIdentifier = .rootContainer,
        name: String
    ) async throws -> NSFileProviderItemIdentifier {
        try await db.child(of: parentId, name: name).id
    }

    func parent(
        of itemId: NSFileProviderItemIdentifier
    ) async throws -> NSFileProviderItemIdentifier {
        try await db.parent(of: itemId).id
    }

    func item(
        for itemId: NSFileProviderItemIdentifier
    ) async throws -> Item {
        try await db.item(for: itemId)
    }

    func list(
        for itemId: NSFileProviderItemIdentifier
    ) async throws -> [Item] {
        await gate.enter()
        defer { gate.leave() }

        if try await !db.isEnumerated(itemId) {
            try await enumerate(itemId: itemId)
        } else if config.onDemand {
            // Refresh only the folder being requested; never walk its descendants.
            let (updates, _) = try await reconcile(folder: db.item(for: itemId))
            if !updates.isEmpty {
                record(updates)
                await changesDetectedHandler()
            }
        }
        return try await db.children(of: itemId)
    }

    private func enumerate(itemId: NSFileProviderItemIdentifier) async throws {
        await logger.info("Enumerating \(ref(for: itemId))")
        let sshItems = try await entries(of: itemId)
        try await db.upsert(parentId: itemId, sshItems: sshItems)
        for sshItem in sshItems {
            logger.info("Enumerate new: \(sshItem)")
        }
        try await db.markEnumerated(itemId)
    }
}

// MARK: - Change Tracking

extension Session {
    func resumeAnchor(_ previous: UInt64) {
        anchor = previous
    }

    func setWatched(_ itemIds: Set<NSFileProviderItemIdentifier>) async {
        let itemIds = itemIds.subtracting([.workingSet, .trashContainer])
        guard itemIds != watched else { return }
        if !itemIds.isSubset(of: watched) {
            schedule.recordWatchStarted()
        }
        watched = itemIds

        var refs: [Ref] = []
        for itemId in watched {
            refs.append(await ref(for: itemId))
        }
        logger.notice("Watching: \(refs)")
    }

    func changes(since prevAnchor: UInt64) -> (UInt64, [Change]) {
        let result =
            changes
            .filter { anchor, _ in anchor > prevAnchor }
            .flatMap { _, rowChanges in rowChanges }

        changes.removeAll { anchor, _ in anchor <= prevAnchor }

        return (anchor, result)
    }

    func pollAll() async throws {
        let newChanges = try await gate.reconcile {
            logger.info("Poll: \(config.url), anchor: \(anchor)")

            let reconcileTask = Task { try await reconcileAll() }
            self.reconcileTask = reconcileTask
            defer { self.reconcileTask = nil }
            return try await reconcileTask.value
        }

        schedule.recordPollAll(at: ContinuousClock.now)
        guard !newChanges.isEmpty else {
            log.info("No changes on server")
            return
        }

        record(newChanges)

        logger.notice(
            "Polled: \(newChanges.count) change(s), anchor: \(anchor)"
        )
        log.notice("Detected \(newChanges.count) change(s) on server")
        await changesDetectedHandler()
    }

    func reconcileAll() async throws -> [Change] {
        await materialized.refresh().value
        var allChanges: [Change] = []
        var folders: [Item] = try await [
            db.item(for: .rootContainer),
            db.item(for: .trashContainer),
        ]

        while !folders.isEmpty {
            try Task.checkCancellation()
            let nextFolder = folders.removeFirst()
            let (changes, remainder) = try await reconcile(
                folder: nextFolder
            )
            allChanges.append(contentsOf: changes)
            folders.append(contentsOf: remainder)
        }

        return allChanges
    }

    func pollWatched() async throws {
        let newChanges: [Change] = try await gate.reconcile {
            guard !watched.isEmpty else { return [] }

            logger.info(
                "Poll: \(config.url), anchor: \(anchor), items: \(watched)"
            )

            let reconcileTask = Task { try await reconcileWatched() }
            self.reconcileTask = reconcileTask
            defer { self.reconcileTask = nil }
            return try await reconcileTask.value
        }

        schedule.recordPollWatched(at: ContinuousClock.now)
        guard !newChanges.isEmpty else {
            return
        }

        record(newChanges)

        logger.notice(
            "Polled: \(newChanges.count) change(s), anchor: \(anchor), items: \(watched)"
        )
        log.notice("Detected \(newChanges.count) change(s) on server")
        await changesDetectedHandler()
    }

    func reconcileWatched() async throws -> [Change] {
        await materialized.refresh().value
        var allChanges: [Change] = []

        for itemId in Array(watched) {
            try Task.checkCancellation()
            do {
                let item = try await db.item(for: itemId)
                let changes: [Change]
                if item.kind == .folder {
                    (changes, _) = try await reconcile(folder: item)
                } else {
                    changes = try await reconcile(file: item)
                }
                allChanges.append(contentsOf: changes)
            } catch CoreError.serverUnreachable {
                throw CoreError.serverUnreachable
            } catch CoreError.itemNotFound {
                watched.remove(itemId)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logger.error("Reconcile watched \(itemId) failed: \(error)")
            }
        }

        return allChanges
    }

    private func reconcile(file dbItem: Item) async throws -> [Change] {
        if let parentId = dbItem.parentId,
            let rule = try await ignores.rule(
                ignoring: dbItem.name,
                in: db.path(for: parentId),
                isDirectory: dbItem.kind.isDirectory
            )
        {
            return try await hideDataless(dbItem, by: rule)
        }

        let attrs: SFTPAttributes
        do {
            attrs = try await attributes(for: dbItem.id)
        } catch CoreError.itemNotFound {
            logger.info("Reconcile deleted: \(dbItem)")
            await log.info("Removed \(ref(for: dbItem.id).display)")
            try await db.remove(dbItem.id)
            await cache.invalidate(dbItem.id)
            watched.remove(dbItem.id)
            return [.delete(itemId: dbItem.rawId)]
        }

        guard let parentId = dbItem.parentId else { return [] }
        let sshItem = try await sshItem(
            for: dbItem.name,
            in: parentId,
            from: attrs
        )
        return try await reconcile(
            [dbItem.name: dbItem],
            against: [sshItem],
            parentId: parentId
        )
    }

    private func reconcile(folder: Item) async throws -> ([Change], [Item]) {
        var changes: [Change] = []
        var remainder: [Item] = []

        let dbItems = try await Dictionary(
            uniqueKeysWithValues: db.children(of: folder.id).map {
                ($0.name, $0)
            }
        )

        var sshItems: [String: SSHItem] = [:]
        for sshItem in try await entries(of: folder.id) {
            sshItems[sshItem.name] = sshItem
        }

        changes.append(
            contentsOf: try await reconcile(
                dbItems,
                against: Array(sshItems.values),
                parentId: folder.id
            )
        )

        for (name, sshItem) in sshItems {
            if let dbItem = dbItems[name],
                dbItem.kind == sshItem.kind,
                dbItem.kind == .folder,
                dbItem.enumeratedAt != nil
            {
                remainder.append(dbItem)
            }
        }

        let dir = try await db.path(for: folder.id)
        var deleted: [Item] = []
        for (name, dbItem) in dbItems where sshItems[name] == nil {
            if let rule = ignores.rule(
                ignoring: dbItem.name,
                in: dir,
                isDirectory: dbItem.kind.isDirectory
            ) {
                changes.append(
                    contentsOf: try await hideDataless(dbItem, by: rule)
                )
                continue
            }
            logger.info("Reconcile deleted: \(dbItem)")
            deleted.append(dbItem)
        }
        changes.append(contentsOf: try await remove(deleted))

        return (changes, remainder)
    }

    private func reconcile(
        _ dbItems: [String: Item],
        against sshItems: [SSHItem],
        parentId: NSFileProviderItemIdentifier
    ) async throws -> [Change] {
        var replaced: [Item] = []
        for sshItem in sshItems {
            if let dbItem = dbItems[sshItem.name], dbItem.kind != sshItem.kind {
                logger.info("Reconcile replaced: \(dbItem) -> \(sshItem)")
                replaced.append(dbItem)
            }
        }
        var changes = try await remove(replaced)

        let newItems = try await db.upsert(
            parentId: parentId,
            sshItems: sshItems
        )

        for (sshItem, newItem) in zip(sshItems, newItems) {
            guard let dbItem = dbItems[sshItem.name],
                dbItem.kind == sshItem.kind
            else {
                logger.info("Reconcile new: \(sshItem)")
                await log.info("Added \(ref(for: newItem.id).display)")
                changes.append(.update(item: newItem))
                continue
            }

            if changed(dbItem, versus: sshItem) {
                logger.info("Reconcile changed: \(dbItem) -> \(sshItem)")
                await log.info("Changed \(ref(for: newItem.id).display)")
                if dbItem.kind == .file {
                    await cache.invalidate(dbItem.id)
                }
                changes.append(.update(item: newItem))
            }
        }

        return changes
    }

    private func remove(_ dbItems: [Item]) async throws -> [Change] {
        guard !dbItems.isEmpty else { return [] }
        for dbItem in dbItems {
            await log.info("Removed \(ref(for: dbItem.id).display)")
        }
        try await db.remove(dbItems.map(\.id))
        for dbItem in dbItems {
            await cache.invalidate(dbItem.id)
        }
        return dbItems.map { .delete(itemId: $0.rawId) }
    }

    private func changed(_ dbItem: Item, versus sshItem: SSHItem) -> Bool {
        switch dbItem.kind {
        case .file:
            dbItem.size != sshItem.size
                || dbItem.flags != sshItem.flags
                || dbItem.createTime != sshItem.createTime
                || dbItem.modifyTime != sshItem.modifyTime
        case .folder, .package:
            dbItem.flags != sshItem.flags
                || dbItem.createTime != sshItem.createTime
                || dbItem.modifyTime != sshItem.modifyTime
        case .symlink:
            dbItem.createTime != sshItem.createTime
                || dbItem.modifyTime != sshItem.modifyTime
        }
    }

    private func record(_ newChanges: [Change]) {
        let now = UInt64(Date().timeIntervalSince1970 * 1_000_000_000)
        anchor = max(now, anchor + 1)
        changes.append((anchor, newChanges))
    }
}

// MARK: - Materialized Items

extension Session {
    @discardableResult
    func refreshMaterialized() async -> Task<Void, Never> {
        await materialized.refresh()
    }

    private func materializedChanged(
        added: Set<NSFileProviderItemIdentifier>,
        removed: Set<NSFileProviderItemIdentifier>
    ) async {
        for itemId in added {
            await logger.info("Materialized: \(ref(for: itemId))")
        }
        var changes: [Change] = []
        for itemId in removed {
            let ref = await ref(for: itemId)
            guard let item = try? await db.item(for: itemId) else {
                logger.info("Dematerialized: \(ref)")
                continue
            }
            let message: LogMessage = "Evicted \(ref)"
            logger.info("\(message.debug)")
            fileLog.info(message.display)
            do {
                changes.append(contentsOf: try await hideIfIgnored(item))
            } catch {
                logger.error("Failed to hide ignored \(ref): \(error)")
            }
        }
        guard !changes.isEmpty else { return }
        record(changes)
        await changesDetectedHandler()
    }

    private func hideIfIgnored(_ item: Item) async throws -> [Change] {
        guard let rule = try await coveringRule(for: item) else { return [] }
        return try await hideDataless(item, by: rule)
    }
}

// MARK: - Mutations

extension Session {
    @discardableResult
    func setAttributes(
        for itemId: NSFileProviderItemIdentifier,
        flags: Item.Flags? = nil,
        accessTime: Date? = nil,
        modifyTime: Date? = nil,
        snapshot: IgnoreSnapshot?
    ) async throws -> Item {
        await gate.enter()
        defer { gate.leave() }

        let ref = await ref(for: itemId)
        if let rule = try await rule(for: itemId, snapshot: snapshot) {
            logIgnored("Ignore set attributes of \(ref)", by: rule)
            throw CoreError.ignored
        }

        let changes = {
            var changes: [String] = []
            if let accessTime { changes.append("accessTime: \(accessTime)") }
            if let modifyTime { changes.append("modifyTime: \(modifyTime)") }
            if let flags { changes.append("permissions: \(flags)") }
            return changes
        }().joined(separator: ", ")

        try await perform(
            with: itemId,
            recording: "Set attributes of \(ref) to \(changes)"
        ) {
            try await sftp.setAttributes(
                at: path(for: itemId),
                followSymlinks: false,
                permissions: flags?.mode(umask: 0o022),
                accessTime: accessTime,
                modifyTime: modifyTime
            )
        }
        try await db.setAttributes(
            for: itemId,
            flags: flags,
            accessTime: accessTime,
            modifyTime: modifyTime
        )
        return try await item(for: itemId)
    }

    func createSymlink(
        _ name: String,
        in parentId: NSFileProviderItemIdentifier,
        target: String,
        snapshot: IgnoreSnapshot?
    ) async throws -> Item {
        await gate.enter()
        defer { gate.leave() }

        let ref = await ref(for: name, in: parentId)
        if let rule = try await rule(
            for: name,
            in: parentId,
            isDirectory: false,
            snapshot: snapshot
        ) {
            logIgnored("Ignore create symlink at \(ref)", by: rule)
            throw CoreError.ignored
        }

        try await moveConflictToTrash(name, in: parentId, keeping: nil)

        try await perform(
            with: parentId,
            recording: "Create symlink from \(ref) to \(target)"
        ) {
            try await creatingTrash(in: parentId) {
                try await sftp.makeSymlink(
                    to: target,
                    at: path(for: name, in: parentId)
                )
            }
        }
        return try await record(
            name,
            in: parentId,
            kind: .symlink(target: target)
        )
    }

    func createDirectory(
        _ name: String,
        in parentId: NSFileProviderItemIdentifier,
        flags: Item.Flags = .all,
        snapshot: IgnoreSnapshot?
    ) async throws -> Item {
        await gate.enter()
        defer { gate.leave() }

        let ref = await ref(for: name, in: parentId)
        if let rule = try await rule(
            for: name,
            in: parentId,
            isDirectory: true,
            snapshot: snapshot
        ) {
            logIgnored("Ignore create directory \(ref)", by: rule)
            throw CoreError.ignored
        }

        try await moveConflictToTrash(name, in: parentId, keeping: nil)

        try await perform(
            with: parentId,
            recording: "Create directory \(ref)"
        ) {
            try await creatingTrash(in: parentId) {
                try await sftp.makeDirectory(
                    at: path(for: name, in: parentId),
                    mode: flags.mode
                )
            }
        }
        let item = try await record(
            name,
            in: parentId,
            kind: .init(directoryNamed: name)
        )
        try await db.markEnumerated(item.id)
        return item
    }

    @discardableResult
    func move(
        _ itemId: NSFileProviderItemIdentifier,
        to newParentId: NSFileProviderItemIdentifier,
        name newName: String,
        snapshot: IgnoreSnapshot?
    ) async throws -> Item {
        await gate.enter()
        defer { gate.leave() }

        return try await moves.withLock {
            let from = await ref(for: itemId)
            let to = await ref(for: newName, in: newParentId)
            let rule =
                newParentId == .trashContainer
                ? try await rule(for: itemId, snapshot: snapshot)
                : try await rule(
                    for: newName,
                    in: newParentId,
                    isDirectory: db.item(for: itemId).kind.isDirectory,
                    snapshot: snapshot
                )
            if let rule {
                logIgnored("Ignore move of \(from) to \(to)", by: rule)
                throw CoreError.ignored
            }

            let oldParentId = try await db.parent(of: itemId).id
            let oldName = try await db.name(of: itemId)
            let isCaseOnlyRename =
                oldParentId == newParentId
                && oldName.caseInsensitiveCompare(newName) == .orderedSame
            if newParentId != .trashContainer, !isCaseOnlyRename {
                try await moveConflictToTrash(
                    newName,
                    in: newParentId,
                    keeping: nil
                )
            }

            let oldPath = try await path(for: itemId)
            let newPath = try await path(for: newName, in: newParentId)

            try await perform(
                with: itemId,
                recording: "Move \(from) to \(to)"
            ) {
                try await creatingTrash(in: newParentId) {
                    if config.onDemand {
                        try await sftp.moveWithoutReplacing(from: oldPath, to: newPath)
                    } else {
                        try await sftp.move(from: oldPath, to: newPath)
                    }
                }
            }
            try await refresh(newParentId)
            if oldParentId != newParentId {
                try await refresh(oldParentId)
            }
            try await db.move(itemId, toParent: newParentId, name: newName)
            return try await item(for: itemId)
        }
    }

    func removeFile(
        for itemId: NSFileProviderItemIdentifier,
        baseRevision: Int,
        snapshot: IgnoreSnapshot?
    ) async throws {
        await gate.enter()
        defer { gate.leave() }

        guard try await !forgetIfIgnored(itemId, snapshot: snapshot) else {
            return
        }

        if try await !trashIfChanged(itemId, since: baseRevision) {
            let ref = await ref(for: itemId)
            try await perform(with: itemId, recording: "Remove file \(ref)") {
                try await sftp.removeFile(at: path(for: itemId))
            }
        }
        try await refresh(db.parent(of: itemId).id)
        try await db.remove(itemId)
    }

    func removeDirectory(
        for itemId: NSFileProviderItemIdentifier,
        baseRevision: Int,
        snapshot: IgnoreSnapshot?
    ) async throws {
        await gate.enter()
        defer { gate.leave() }

        guard try await !forgetIfIgnored(itemId, snapshot: snapshot) else {
            return
        }

        if try await !trashIfChanged(itemId, since: baseRevision) {
            try await perform(
                with: itemId,
                recording: "Remove directory \(ref(for: itemId))"
            ) {
                try await sftp.removeDirectoryRecursively(
                    at: path(for: itemId)
                )
            }
        }
        try await refresh(db.parent(of: itemId).id)
        try await db.remove(itemId)
    }

    private func forgetIfIgnored(
        _ itemId: NSFileProviderItemIdentifier,
        snapshot: IgnoreSnapshot?
    ) async throws -> Bool {
        guard let rule = try await rule(for: itemId, snapshot: snapshot)
        else { return false }
        await logIgnored("Ignore remove of \(ref(for: itemId))", by: rule)
        try await db.remove(itemId)
        await cache.invalidate(itemId)
        return true
    }
}

// MARK: - Conflicts

extension Session {
    private func conflicts(
        at name: String,
        in parentId: NSFileProviderItemIdentifier,
        baseRevision: Int?
    ) async throws -> Bool {
        guard let baseRevision, let item = try? await db.child(of: parentId, name: name)
        else { return true }
        return try await changedOnServer(item, since: baseRevision)
    }

    private func trashIfChanged(
        _ itemId: NSFileProviderItemIdentifier,
        since baseRevision: Int
    ) async throws -> Bool {
        let item = try await db.item(for: itemId)
        guard let parentId = item.parentId,
            try await changedOnServer(item, since: baseRevision)
        else { return false }
        try await moveConflictToTrash(item.name, in: parentId, keeping: itemId)
        return true
    }

    private func changedOnServer(
        _ item: Item,
        since baseRevision: Int
    ) async throws -> Bool {
        guard item.revision == baseRevision else { return true }
        let attrs: SFTPAttributes
        do {
            attrs = try await attributes(for: item.id)
        } catch CoreError.itemNotFound {
            return false
        }
        return attrs.itemSize != item.size
            || attrs.modifyTime?.truncate() != item.modifyTime
    }

    private func moveConflictToTrash(
        _ name: String,
        in parentId: NSFileProviderItemIdentifier,
        keeping keptId: NSFileProviderItemIdentifier?
    ) async throws {
        let conflictPath = try await path(for: name, in: parentId)
        let exists = try await perform(with: parentId) {
            try await sftp.attributesIfExists(at: conflictPath) != nil
        }
        guard exists else { return }

        // Preserve both the remote original and the local pending edit.
        if config.onDemand { throw CoreError.cannotSynchronize }

        let trashName = try await freeTrashName(for: name)
        let trashPath = try await path(for: trashName, in: .trashContainer)
        let from = await ref(for: name, in: parentId)
        let to = await ref(for: trashName, in: .trashContainer)
        try await perform(
            with: parentId,
            recording: "Move conflicting \(from) to \(to)",
            at: .notice
        ) {
            try await creatingTrash(in: .trashContainer) {
                try await sftp.move(from: conflictPath, to: trashPath)
            }
        }

        let trashed: Item
        if let known = try? await db.child(of: parentId, name: name),
            known.id != keptId
        {
            try await db.move(
                known.id,
                toParent: .trashContainer,
                name: trashName
            )
            trashed = try await db.item(for: known.id)
        } else {
            let attrs = try await attributes(
                for: trashName,
                in: .trashContainer
            )
            trashed = try await upsert(
                parentId: .trashContainer,
                sshItem: sshItem(
                    for: trashName,
                    in: .trashContainer,
                    from: attrs
                )
            )
        }
        record([.update(item: trashed)])
        await changesDetectedHandler()
    }

    private func freeTrashName(for name: String) async throws -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "h.mm.ss a"
        let time = formatter.string(from: Date())
        var candidate = name
        var copy = 1
        while try await existsInTrash(candidate) {
            let suffix = copy == 1 ? time : "\(time) \(copy)"
            candidate = Self.name(name, suffixedWith: suffix)
            copy += 1
        }
        return candidate
    }

    private func existsInTrash(_ name: String) async throws -> Bool {
        let path = try await path(for: name, in: .trashContainer)
        return try await perform(with: .trashContainer) {
            try await sftp.attributesIfExists(at: path) != nil
        }
    }

    private static func name(
        _ name: String,
        suffixedWith suffix: String
    ) -> String {
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        return ext.isEmpty ? "\(base) \(suffix)" : "\(base) \(suffix).\(ext)"
    }
}

// MARK: - Ignore Rules

extension Session {
    private func rule(
        for itemId: NSFileProviderItemIdentifier,
        snapshot: IgnoreSnapshot?
    ) async throws -> Rule? {
        let item = try await db.item(for: itemId)
        guard let parentId = item.parentId else { return nil }
        return try await rule(
            for: item.name,
            in: parentId,
            isDirectory: item.kind.isDirectory,
            snapshot: snapshot
        )
    }

    private func rule(
        for name: String,
        in parentId: NSFileProviderItemIdentifier,
        isDirectory: Bool,
        snapshot: IgnoreSnapshot?
    ) async throws -> Rule? {
        guard let snapshot else { return nil }
        try await refreshIgnores(from: snapshot)

        return ignores.rule(
            ignoring: name,
            in: try await db.path(for: parentId),
            isDirectory: isDirectory
        )
    }

    private func coveringRule(for item: Item) async throws -> Rule? {
        var item = item
        while let parentId = item.parentId {
            if let rule = ignores.rule(
                ignoring: item.name,
                in: try await db.path(for: parentId),
                isDirectory: item.kind.isDirectory
            ) {
                return rule
            }
            item = try await db.item(for: parentId)
        }
        return nil
    }

    private func hideDataless(
        _ item: Item,
        by rule: Rule
    ) async throws -> [Change] {
        let changes = try await hide(item, by: rule)
        if !changes.isEmpty, let parentId = item.parentId {
            let parent = try await db.item(for: parentId)
            if try await coveringRule(for: parent) != nil {
                try await evictIfEmpty(parent)
            }
        }
        return changes
    }

    private func hide(_ item: Item, by rule: Rule) async throws -> [Change] {
        guard await materialized.isCurrent else { return [] }
        guard await materialized.ids.contains(item.id) else {
            await logIgnored("Hide ignored \(ref(for: item.id))", by: rule)
            try await db.remove(item.id)
            await cache.invalidate(item.id)
            watched.remove(item.id)
            return [.delete(itemId: item.rawId)]
        }
        guard item.kind == .folder else { return [] }
        var changes: [Change] = []
        for child in try await db.children(of: item.id) {
            changes.append(contentsOf: try await hide(child, by: rule))
        }
        try await evictIfEmpty(item)
        return changes
    }

    private func evictIfEmpty(_ folder: Item) async throws {
        guard try await db.children(of: folder.id).isEmpty else { return }
        let ref = await ref(for: folder.id)
        do {
            try await evictItem(folder.id)
            logger.info("Evicted ignored folder: \(ref)")
        } catch {
            logger.notice("Failed to evict ignored folder \(ref): \(error)")
        }
    }

    private func logIgnored(_ message: LogMessage, by rule: Rule) {
        logger.info("\(message.debug): \(rule.source)")
        fileLog.info(message.display, detail: rule.source)
    }

    private func refreshIgnores(from snapshot: IgnoreSnapshot) async throws {
        var folders: [IgnoreFolder] = []
        for folder in snapshot {
            if ignores.knows(folder.path) {
                folders.append(folder)
            } else {
                folders.append(try await resolved(folder))
            }
        }
        await ignoresChanged(ignores.update(folders), poll: true)
    }

    private func resolved(_ folder: IgnoreFolder) async throws -> IgnoreFolder {
        var files: [IgnoreFile] = []
        for file in folder.files {
            guard file.content == .unresolved else {
                files.append(file)
                continue
            }
            if let file = try await readIgnoreFile(file.name, in: folder.path) {
                files.append(file)
            }
        }
        return IgnoreFolder(path: folder.path, files: files)
    }

    private func refreshIgnores(
        from listing: [SFTPDirectory.Entry],
        in dir: String
    ) async throws {
        guard !ignoreFilenames.isEmpty, !dir.hasPrefix(".sshadow/")
        else { return }

        try await loadIgnores(in: ancestors(of: dir))
        let folder = IgnoreFolder(
            path: dir,
            files: try await listedIgnoreFiles(in: listing, at: dir)
        )
        await ignoresChanged(ignores.update([folder]), poll: false)
    }

    private func loadIgnores(in dirs: [String]) async throws {
        var folders: [IgnoreFolder] = []
        for dir in dirs where !ignores.knows(dir) {
            var files: [IgnoreFile] = []
            for name in ignoreFilenames {
                if let file = try await readIgnoreFile(name, in: dir) {
                    files.append(file)
                }
            }
            folders.append(IgnoreFolder(path: dir, files: files))
        }
        ignores.update(folders)
    }

    private func listedIgnoreFiles(
        in listing: [SFTPDirectory.Entry],
        at dir: String
    ) async throws -> [IgnoreFile] {
        var files: [IgnoreFile] = []
        for entry in listing {
            let name = entry.name
            guard entry.attributes.type != .directory,
                ignoreFilenames.contains(name)
            else { continue }
            if ignores.isCurrent(
                name,
                in: dir,
                at: entry.attributes.ignoreFileVersion
            ) {
                files.append(IgnoreFile(name: name, content: .unresolved))
            } else if let file = try await readIgnoreFile(name, in: dir) {
                files.append(file)
            }
        }
        return files
    }

    private func ignoresChanged(_ dirs: [String], poll: Bool) async {
        guard !dirs.isEmpty else { return }
        for dir in dirs {
            let name = dir.isEmpty ? "Root" : "\"\(dir)\""
            let message = "Ignore rules changed in \(name)"
            logger.info(message)
            fileLog.info(message)
        }
        if poll { schedule.requestPollAll(at: ContinuousClock.now) }
        await ignoreRulesChangedHandler()
    }

    private func readIgnoreFile(
        _ name: String,
        in dir: String
    ) async throws -> IgnoreFile? {
        let path = subpath(name, in: dir)
        return try await perform(with: .rootContainer) {
            do {
                logger.info("Read \"\(path)\"")
                return try await sftp.withFile(
                    at: config.path(for: path),
                    access: .readOnly
                ) { file in
                    let data = try await file.read()
                    let version = try await file.attributes().ignoreFileVersion
                    return IgnoreFile(
                        name: name,
                        content: .loaded(
                            String(decoding: data, as: UTF8.self),
                            version: version
                        )
                    )
                }
            } catch SSHError.sftp(.noSuchFile, _) {
                return nil
            }
        }
    }
}

// MARK: - Transfers

extension Session {
    func upload(
        _ name: String,
        to parentId: NSFileProviderItemIdentifier,
        file url: URL,
        baseRevision: Int?,
        chunkSize: Int = SFTPLimits.defaultBufferSize,
        snapshot: IgnoreSnapshot?,
        progress: Progress
    ) async throws -> Item {
        await gate.enter()
        defer { gate.leave() }

        let ref = await ref(for: name, in: parentId)
        let manifest = try Manifest(from: url)
        if let rule = try await rule(
            for: name,
            in: parentId,
            isDirectory: manifest.root.kind == .folder,
            snapshot: snapshot
        ) {
            logIgnored("Ignore upload of \(ref)", by: rule)
            throw CoreError.ignored
        }

        progress.kind = .file
        progress.fileOperationKind = .uploading

        let transfer = await transfers.begin(
            name: name,
            progress: progress
        )
        defer { transfers.end(transfer: transfer) }

        if let itemId = try? await child(of: parentId, name: name) {
            await cache.invalidate(itemId)
        }

        let message: LogMessage = "Upload \(ref)"
        let estimator = ThroughputEstimator(
            progress: progress,
            totalUnitCount: Int64(manifest.totalSize()),
            reporters: [
                transferProgressReporter(for: transfer),
                loggingProgressReporter(message),
            ]
        )

        try await performTransfer(
            with: parentId,
            recording: message,
            estimator: estimator,
            progress: progress
        ) {
            let kind = manifest.root.kind
            let staged = stagingName()
            let stagedPath = config.onDemand
                ? try await path(for: ".tailmount-upload-\(staged)", in: parentId)
                : stagingPath(staged)
            let writeStaged = {
                try await self.write(
                    manifest,
                    from: url,
                    to: stagedPath,
                    chunkSize: chunkSize,
                    estimator: estimator,
                    progress: progress
                )
            }
            do {
                do {
                    try await writeStaged()
                } catch SSHError.sftp(.noSuchFile, _) {
                    guard !config.onDemand else { throw CoreError.itemNotFound }
                    logger.info("Uploads folder doesn't exist, creating")
                    await removeStaged(staged, kind: kind)
                    try await sftp.createDirectoryRecursively(at: stagingPath)
                    try await writeStaged()
                }
                if try await conflicts(
                    at: name,
                    in: parentId,
                    baseRevision: baseRevision
                ) {
                    let edited = try? await db.child(of: parentId, name: name)
                    try await moveConflictToTrash(
                        name,
                        in: parentId,
                        keeping: baseRevision == nil ? nil : edited?.id
                    )
                }
                let target = try await path(for: name, in: parentId)
                try await creatingTrash(in: parentId) {
                    try await install(
                        staged,
                        source: stagedPath,
                        at: target,
                        kind: kind,
                        replacing: baseRevision != nil
                    )
                }
            } catch {
                await removeStaged(staged, kind: kind, path: stagedPath)
                switch coreError(from: error, itemId: parentId) {
                case CoreError.userCancelled, CoreError.serverUnreachable,
                    CoreError.filenameCollision:
                    throw error
                default:
                    logger.error("Failed to upload \(ref): \(error)")
                    throw CoreError.cannotSynchronize
                }
            }
        }

        let kind: Item.Kind =
            manifest.root.kind == .folder ? .init(directoryNamed: name) : .file
        let item = try await db.markContentChanged(
            record(name, in: parentId, kind: kind).id
        )
        await cache.invalidate(item.id)
        return item
    }

    private func install(
        _ staged: String,
        source: String,
        at target: String,
        kind: Manifest.Entry.Kind,
        replacing: Bool
    ) async throws {
        guard replacing else {
            try await sftp.moveWithoutReplacing(
                from: source,
                to: target
            )
            return
        }
        guard kind == .folder, try await sftp.isDirectory(at: target) else {
            try await sftp.move(from: source, to: target)
            return
        }
        // SFTP cannot replace a nonempty package atomically. Keep the original
        // and let File Provider retain the pending local edit for resolution.
        guard !config.onDemand else { throw CoreError.cannotSynchronize }
        let old = stagingName()
        try await sftp.move(from: target, to: stagingPath(old))
        do {
            try await sftp.move(from: source, to: target)
        } catch {
            try? await sftp.move(from: stagingPath(old), to: target)
            throw error
        }
        await removeStaged(old, kind: kind)
    }

    private func write(
        _ manifest: Manifest,
        from url: URL,
        to root: String,
        chunkSize: Int,
        estimator: ThroughputEstimator,
        progress: Progress
    ) async throws {
        let bufferSize = sftp.limits.writeLength(for: chunkSize)
        for entry in manifest.entries {
            if progress.isCancelled { throw CoreError.userCancelled }
            let remotePath = entry.path(under: root)
            switch entry.kind {
            case .folder:
                try await sftp.makeDirectory(
                    at: remotePath,
                    mode: entry.mode
                )
            case .file:
                let fp = try FileHandle(
                    forReadingFrom: entry.url(under: url)
                )
                defer { try? fp.close() }
                try await sftp.writeFile(
                    at: remotePath,
                    mode: entry.mode
                ) { file in
                    try await file.withWriter { writer in
                        while let data = try fp.read(upToCount: bufferSize) {
                            if progress.isCancelled {
                                throw CoreError.userCancelled
                            }
                            try await writer.write(contentsOf: data)
                            estimator.update(delta: data.count)
                        }
                    }
                }
            case .symlink(let target):
                try await sftp.makeSymlink(to: target, at: remotePath)
            }
        }
    }

    func download(
        itemId: NSFileProviderItemIdentifier,
        chunkSize: Int = SFTPLimits.defaultBufferSize,
        progress: Progress
    ) async throws -> (URL, Item) {
        await gate.enter()
        defer { gate.leave() }

        let item = try await item(for: itemId)
        if let rule = try await coveringRule(for: item) {
            await logIgnored("Ignore download of \(ref(for: itemId))", by: rule)
            throw CoreError.itemNotFound
        }
        let url = groupUrl.appending(path: itemId.rawValue)
        let manifest = try await manifest(for: item)

        let fm = FileManager.default
        if fm.fileExists(atPath: url.path(percentEncoded: false)) {
            try fm.removeItem(at: url)
        }

        progress.kind = .file
        progress.fileOperationKind = .downloading

        let transfer = await transfers.begin(
            name: item.name,
            progress: progress
        )
        defer { transfers.end(transfer: transfer) }

        let message: LogMessage = await "Download \(ref(for: itemId))"
        let estimator = ThroughputEstimator(
            progress: progress,
            totalUnitCount: Int64(manifest.totalSize()),
            reporters: [
                transferProgressReporter(for: transfer),
                loggingProgressReporter(message),
            ]
        )

        try await performTransfer(
            with: itemId,
            recording: message,
            estimator: estimator,
            progress: progress
        ) {
            let root = try await path(for: itemId)
            let bufferSize = sftp.limits.readLength(for: chunkSize)

            for entry in manifest.entries {
                if progress.isCancelled { throw CoreError.userCancelled }
                let localUrl = entry.url(under: url)
                switch entry.kind {
                case .folder:
                    try fm.createDirectory(
                        at: localUrl,
                        withIntermediateDirectories: false,
                        attributes: [.posixPermissions: entry.mode]
                    )
                case .file:
                    let handle = try FileHandle(for: localUrl, mode: entry.mode)
                    defer { try? handle.close() }
                    try await sftp.withFile(
                        at: entry.path(under: root),
                        access: .readOnly
                    ) { fp in
                        for try await data in fp.stream(bufferSize: bufferSize) {
                            if progress.isCancelled {
                                throw CoreError.userCancelled
                            }
                            try handle.write(contentsOf: data)
                            estimator.update(delta: data.count)
                        }
                    }
                case .symlink(let target):
                    try fm.createSymbolicLink(
                        atPath: localUrl.path(percentEncoded: false),
                        withDestinationPath: target
                    )
                }
            }
        }

        return (url, item)
    }

    private func manifest(for item: Item) async throws -> Manifest {
        guard item.kind.isDirectory else {
            let kind = Manifest.Entry.Kind.file(size: item.size ?? 0)
            return try Manifest(entries: [
                Manifest.Entry(path: "", kind: kind)
            ])
        }
        return try await perform(with: item.id) {
            try await Manifest(from: path(for: item.id), sftp: sftp)
        }
    }

    func stream(
        itemId: NSFileProviderItemIdentifier,
        range: Range<UInt64>,
        progress: Progress
    ) async throws -> (URL, Range<UInt64>) {
        await gate.enter()
        defer { gate.leave() }

        let item = try await item(for: itemId)
        let file = File(item: item)
        let url = groupUrl.appending(path: "\(itemId.rawValue)")
        let slice = file.slice(for: range)

        logger.info("Stream \(range) -> \(slice) into \(url)")
        let handle = try FileHandle(for: url)
        defer { try? handle.close() }

        progress.kind = .file
        progress.fileOperationKind = .downloading

        let estimator = ThroughputEstimator(
            progress: progress,
            totalUnitCount: Int64(slice.byteRange.length),
            reporters: [loggingProgressReporter("Stream \(slice)")]
        )
        defer { estimator.finalize() }

        for chunk in slice {
            if progress.isCancelled {
                logger.info("Stream \(slice) cancelled")
                throw CoreError.userCancelled
            }
            let data = try await cache.fetch(chunk)
            try handle.seek(toOffset: chunk.byteRange.lowerBound)
            try handle.write(contentsOf: data)
            estimator.update(delta: data.count)
        }

        let prefetchRange =
            slice.chunks.upperBound..<slice.chunks.upperBound
            + FileCache.prefetchWindow
        if !prefetchRange.isEmpty {
            for chunkIndex in prefetchRange {
                await cache.prefetch(file.chunk(at: chunkIndex))
            }
        }

        return (url, slice.byteRange)
    }

    func removeStaleUploads(
        olderThan age: TimeInterval = 24 * 60 * 60
    ) async {
        let cutoff = Date.now.addingTimeInterval(-age)
        let stale: [(String, Manifest.Entry.Kind)]
        do {
            stale = try await sftp.withDirectory(at: stagingPath) { dir in
                var stale: [(String, Manifest.Entry.Kind)] = []
                for try await entry in dir {
                    guard let modifyTime = entry.attributes.modifyTime,
                        modifyTime < cutoff
                    else { continue }
                    let kind: Manifest.Entry.Kind =
                        entry.attributes.type == .directory
                        ? .folder : .file(size: 0)
                    stale.append((entry.name, kind))
                }
                return stale
            }
        } catch SSHError.sftp(.noSuchFile, _) {
            return
        } catch {
            logger.error("Failed to list \(stagingPath): \(error)")
            return
        }
        for (name, kind) in stale {
            await removeStaged(name, kind: kind)
        }
    }

    private func removeStaged(
        _ name: String,
        kind: Manifest.Entry.Kind,
        path explicitPath: String? = nil
    ) async {
        let path = explicitPath ?? stagingPath(name)
        do {
            if kind == .folder {
                try await sftp.removeDirectoryRecursively(at: path)
            } else {
                try await sftp.removeFile(at: path)
            }
            logger.notice("Removed staged upload: \(path)")
        } catch SSHError.sftp(.noSuchFile, _) {
            return
        } catch {
            logger.error("Failed to remove staged upload \(path): \(error)")
        }
    }

    private func stagingName() -> String {
        UUID().uuidString
    }

    private var stagingPath: String {
        config.path(for: ".sshadow/uploads")
    }

    private func stagingPath(_ name: String) -> String {
        "\(stagingPath)/\(name)"
    }

    private func performTransfer(
        with itemId: NSFileProviderItemIdentifier,
        recording message: LogMessage,
        estimator: ThroughputEstimator,
        progress: Progress,
        _ work: () async throws -> Void
    ) async throws {
        logger.info(message.debug)
        defer { estimator.finalize() }
        do {
            try await perform(with: itemId, work)
            fileLog.info(message.display, detail: progress.report)
        } catch CoreError.userCancelled {
            logger.info("Cancelled: \(message.debug)")
            fileLog.info(message.display, detail: "Cancelled")
            throw CoreError.userCancelled
        } catch {
            logger.error("Failed: \(message.debug): \(error)")
            fileLog.error(message.display, detail: error.localizedDescription)
            throw error
        }
    }

    private func transferProgressReporter(
        for transfer: Transfer
    ) -> ThrottledProgressReporter {
        ThrottledProgressReporter(
            frequency: TimeInterval(0.2),
            onUpdate: { _ in transfer.update() },
            onFinalize: { _ in transfer.update() }
        )
    }

    private func loggingProgressReporter(
        _ message: LogMessage
    ) -> ThrottledProgressReporter {
        ThrottledProgressReporter(
            frequency: TimeInterval(1.0),
            onUpdate: {
                logger.debug("\(message.debug): \($0.report)")
            },
            onFinalize: {
                logger.info("Finished: \(message.debug): \($0.report)")
            }
        )
    }
}

// MARK: - Shared Plumbing

extension Session {
    func ref(for itemId: NSFileProviderItemIdentifier) async -> Ref {
        Ref(
            path: try? await db.path(for: itemId),
            anchor: .item(id: itemId.rawValue)
        )
    }

    func ref(
        for name: String,
        in parentId: NSFileProviderItemIdentifier
    ) async -> Ref {
        Ref(
            path: try? await db.path(for: name, in: parentId),
            anchor: .parent(id: parentId.rawValue)
        )
    }

    func path(
        for itemId: NSFileProviderItemIdentifier
    ) async throws -> String {
        try await config.path(for: db.path(for: itemId))
    }

    func path(
        for name: String,
        in parentId: NSFileProviderItemIdentifier
    ) async throws -> String {
        try await config.path(for: db.path(for: name, in: parentId))
    }

    @discardableResult
    func upsert(
        parentId: NSFileProviderItemIdentifier,
        sshItem: SSHItem
    ) async throws -> Item {
        try await db.upsert(
            parentId: parentId,
            name: sshItem.name,
            kind: sshItem.kind,
            size: sshItem.size,
            flags: sshItem.flags,
            accessTime: sshItem.accessTime,
            modifyTime: sshItem.modifyTime,
            createTime: sshItem.createTime
        )
    }

    private func record(
        _ name: String,
        in parentId: NSFileProviderItemIdentifier,
        kind: Item.Kind
    ) async throws -> Item {
        let attrs = try await attributes(for: name, in: parentId)
        try await refresh(parentId)
        return try await db.upsert(
            parentId: parentId,
            name: name,
            kind: kind,
            size: attrs.itemSize,
            flags: .from(attrs.permissions),
            accessTime: attrs.accessTime,
            modifyTime: attrs.modifyTime,
            createTime: nil
        )
    }

    private func attributes(
        for name: String,
        in parentId: NSFileProviderItemIdentifier
    ) async throws -> SFTPAttributes {
        try await perform(with: parentId) {
            try await sftp.attributes(
                at: path(for: name, in: parentId),
                followSymlinks: false
            )
        }
    }

    private func refresh(_ itemId: NSFileProviderItemIdentifier) async throws {
        let attrs = try await attributes(for: itemId)
        try await db.refresh(
            itemId,
            size: attrs.itemSize,
            flags: .from(attrs.permissions),
            accessTime: attrs.accessTime,
            modifyTime: attrs.modifyTime,
            createTime: nil
        )
    }

    private func attributes(
        for itemId: NSFileProviderItemIdentifier
    ) async throws -> SFTPAttributes {
        try await perform(with: itemId) {
            try await sftp.attributes(
                at: path(for: itemId),
                followSymlinks: false
            )
        }
    }

    private func entries(
        of itemId: NSFileProviderItemIdentifier
    ) async throws -> [SSHItem] {
        let listing: [SFTPDirectory.Entry]
        do {
            listing = try await withDirectory(for: itemId) { dir in
                var listing: [SFTPDirectory.Entry] = []
                for try await entry in dir { listing.append(entry) }
                return listing
            }
        } catch CoreError.itemNotFound where itemId == .trashContainer {
            return []
        }

        let dir = try await db.path(for: itemId)
        try await refreshIgnores(from: listing, in: dir)

        var entries: [SSHItem] = []
        for entry in listing {
            let name = entry.name
            if itemId == .rootContainer, name == ".sshadow" { continue }
            let isDirectory = entry.attributes.type == .directory
            if ignores.rule(ignoring: name, in: dir, isDirectory: isDirectory)
                != nil
            {
                continue
            }
            entries.append(
                try await sshItem(for: name, in: itemId, from: entry.attributes)
            )
        }
        return entries
    }

    private func withDirectory<T: Sendable>(
        for itemId: NSFileProviderItemIdentifier,
        _ work: @Sendable (SFTPDirectory) async throws -> T
    ) async throws -> T {
        try await perform(with: itemId) {
            try await sftp.withDirectory(
                at: path(for: itemId),
                perform: work
            )
        }
    }

    private func sshItem(
        for name: String,
        in parentId: NSFileProviderItemIdentifier,
        from attrs: SFTPAttributes
    ) async throws -> SSHItem {
        let kind: Item.Kind =
            switch attrs.type {
            case .directory:
                .init(directoryNamed: name)
            case .symlink:
                .symlink(
                    target: try await symlinkTarget(
                        for: name,
                        in: parentId
                    )
                )
            default:
                .file
            }

        return SSHItem(
            name: name,
            kind: kind,
            size: attrs.itemSize,
            flags: .from(attrs.permissions),
            accessTime: attrs.accessTime,
            modifyTime: attrs.modifyTime,
            createTime: nil
        )
    }

    private func symlinkTarget(
        for name: String,
        in parentId: NSFileProviderItemIdentifier
    ) async throws -> String {
        try await perform(with: parentId) {
            try await sftp.symlinkTarget(
                at: path(for: name, in: parentId)
            )
        }
    }

    private func read(
        _ itemId: NSFileProviderItemIdentifier,
        range: Range<UInt64>
    ) async throws -> Data {
        try await withFile(
            for: itemId,
            access: .readOnly
        ) { file in
            try await file.read(range)
        }
    }

    private func withFile<T: Sendable>(
        for itemId: NSFileProviderItemIdentifier,
        access: SFTPFile.AccessMode,
        _ work: @Sendable (SFTPFile) async throws -> T
    ) async throws -> T {
        try await perform(with: itemId) {
            try await sftp.withFile(
                at: path(for: itemId),
                access: access,
                perform: work
            )
        }
    }

    private func perform<T>(
        with itemId: NSFileProviderItemIdentifier,
        recording message: LogMessage? = nil,
        at level: Event.Level = .info,
        _ work: () async throws -> T
    ) async throws -> T {
        if let message { logger.info(message.debug) }
        do {
            let result = try await work()
            if let message { fileLog.log(level: level, message.display) }
            return result
        } catch {
            let mapped = coreError(from: error, itemId: itemId)
            if let message {
                logger.error("Failed: \(message.debug): \(error) -> \(mapped)")
                fileLog.error(message.display, error: mapped)
            }
            if case CoreError.serverUnreachable = mapped {
                await connectionLostHandler(ConnectionError(from: error))
            }
            throw mapped
        }
    }

    private func creatingTrash<T>(
        in parentId: NSFileProviderItemIdentifier,
        _ work: () async throws -> T
    ) async throws -> T {
        if config.onDemand, parentId == .trashContainer {
            throw CoreError.featureUnsupported
        }
        do {
            return try await work()
        } catch SSHError.sftp(.noSuchFile, _)
            where parentId == .trashContainer
        {
            logger.info("Trash doesn't exist, creating")
            try await sftp.createDirectoryRecursively(
                at: path(for: .trashContainer)
            )
            return try await work()
        }
    }

    private func coreError(
        from error: any Error,
        itemId: NSFileProviderItemIdentifier
    ) -> any Error {
        guard let error = error as? SSHError else { return error }

        switch error {
        case .connectionFailed, .closed, .sftp(.connectionLost, _),
            .sftp(.noConnection, _):
            logger.error("SSH connection lost: \(error)")
            return CoreError.serverUnreachable
        case .sftp(.noSuchFile, _):
            return CoreError.itemNotFound(itemId.rawValue)
        case .sftp(.permissionDenied, _):
            return CoreError.permissionDenied
        case .sftp(.fileAlreadyExists, _):
            return CoreError.filenameCollision
        case .sftp(.failure, let message):
            logger.error("SFTP operation failed: \(message)")
            return CoreError.unknown(domain: "SFTP", code: 0, message: message)
        default:
            return error
        }
    }
}
