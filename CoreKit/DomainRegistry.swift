import Common
import FileProvider
import Foundation
import SwiftData
import SwiftRussh

private let logger = Logger(category: "DomainRegistry")

public actor DomainRegistry {
    typealias DomainSignal = @Sendable (ConnectionConfig) async -> Void
    typealias MaterializedEnumerator =
        @Sendable (ConnectionConfig) throws -> any NSFileProviderEnumerator
    typealias ItemEvictor =
        @Sendable (ConnectionConfig, NSFileProviderItemIdentifier) async throws
        -> Void
    typealias DomainLister = @Sendable () async -> [NSFileProviderDomain]
    typealias DomainRegistrar = @Sendable (NSFileProviderDomain) async throws -> Void
    typealias DomainRemover = @Sendable (NSFileProviderDomain) async -> Void
    typealias DomainDeleter = @Sendable (UUID) -> Void

    public static let shared: DomainRegistry = DomainRegistry(
        signalChanges: { config in
            (config.onDemand ? TailMountCollection.domain : config.domain).signalChanges()
        },
        retryIgnored: { config in
            (config.onDemand ? TailMountCollection.domain : config.domain).retryIgnored()
        },
        materializedItems: { config in
            try config.domain.manager.enumeratorForMaterializedItems()
        },
        evictItem: { config, itemId in
            try await config.domain.manager.evictItem(identifier: itemId)
        },
        connections: Connections.shared,
        transfers: Transfers.shared,
        events: Events.shared
    )

    private let groupUrl: URL
    private let signalChanges: DomainSignal
    private let retryIgnored: DomainSignal
    private let materializedItems: MaterializedEnumerator
    private let evictItem: ItemEvictor
    private let connections: Connections
    private let transfers: Transfers<ContinuousClock>
    private let events: Events<ContinuousClock>
    private let listDomains: DomainLister
    private let registerDomain: DomainRegistrar
    private let removeDomain: DomainRemover
    private let deleteDomain: DomainDeleter

    private var supervisors: [UUID: SessionSupervisor] = [:]
    private var pending: [UUID: Task<SessionSupervisor, Error>] = [:]
    private var collectionDevices: [CollectionDevice] = []
    private var rawCollectionDevices: [CollectionDevice] = []
    private var collectionAnchor = UInt64(Date().timeIntervalSince1970 * 1_000_000_000)
    private var collectionReady = false
    private var collectionSetup: Task<Void, Error>?
    private lazy var collectionBroker = DomainXPCBroker(domain: TailMountCollection.domain, extensionUrl: .builtInExtension)
    private lazy var collectionService = CollectionService(
        devices: { await self.collectionDevices },
        service: { try await self.serviceForCollectionDevice($0) },
        changes: { await self.collectionChanges(since: $0) }
    )

    init(
        groupUrl: URL = SSHadow.groupUrl,
        signalChanges: @escaping DomainSignal,
        retryIgnored: @escaping DomainSignal,
        materializedItems: @escaping MaterializedEnumerator,
        evictItem: @escaping ItemEvictor,
        connections: Connections,
        transfers: Transfers<ContinuousClock>,
        events: Events<ContinuousClock>,
        listDomains: @escaping DomainLister = {
            await NSFileProviderDomain.all()
        },
        registerDomain: @escaping DomainRegistrar = {
            try await NSFileProviderManager.add($0)
        },
        removeDomain: @escaping DomainRemover = {
            await $0.remove()
        },
        deleteDomainDB: @escaping DomainDeleter = {
            DomainDB.delete(id: $0)
        }
    ) {
        self.groupUrl = groupUrl
        self.signalChanges = signalChanges
        self.retryIgnored = retryIgnored
        self.materializedItems = materializedItems
        self.evictItem = evictItem
        self.connections = connections
        self.transfers = transfers
        self.events = events
        self.listDomains = listDomains
        self.registerDomain = registerDomain
        self.removeDomain = removeDomain
        self.deleteDomain = deleteDomainDB
    }

    private func supervisor(
        for domain: NSFileProviderDomain,
        inCollection: Bool = false
    ) async throws -> SessionSupervisor {
        if let supervisor = supervisors[domain.id] { return supervisor }
        if let task = pending[domain.id] { return try await task.value }

        let task = Task {
            let domainDb = try await DomainDB.open(domainId: domain.id)

            let supervisor = SessionSupervisor(
                domain: domain,
                openSession: Session.provider(
                    domainDb: domainDb,
                    groupUrl: groupUrl,
                    signalChanges: signalChanges,
                    retryIgnored: retryIgnored,
                    materializedItems: materializedItems,
                    evictItem: evictItem,
                    transfers: transfers,
                    events: events
                ),
                xpc: inCollection ? CollectionSessionBridge() : nil,
                ext: inCollection ? CollectionSessionBridge() : nil,
                events: events,
                onStatusChange: { status in
                    self.connections.update(status, for: domain.id)
                }
            )
            supervisors[domain.id] = supervisor
            return supervisor
        }

        pending[domain.id] = task
        defer { pending[domain.id] = nil }
        return try await task.value
    }

    /// A Finder location exists independently of an authenticated SSH session.
    public func register(domain: NSFileProviderDomain) async throws {
        try await registerDomain(domain)
        logger.notice("Domain registered without SSH: \(domain)")
    }

    public func prepareOnDemand(
        domain: NSFileProviderDomain,
        configuration: @escaping @Sendable () async throws -> ConnectionConfig
    ) async throws {
        try await ensureCollection()
        let device = CollectionDevice(id: domain.id, name: domain.displayName, enabled: true)
        var devices = rawCollectionDevices.filter { $0.id != device.id }
        devices.append(device)
        updateCollection(devices)
        await (try supervisor(for: domain, inCollection: true)).prepareOnDemand(configuration: configuration)
    }

    public func configureCollection(devices: [CollectionDevice]) async throws {
        updateCollection(devices)
        try await ensureCollection()
    }

    private func updateCollection(_ devices: [CollectionDevice]) {
        rawCollectionDevices = devices
        let names = Dictionary(grouping: devices, by: { $0.name.replacingOccurrences(of: "/", with: ":") })
        let normalized: [CollectionDevice] = devices.map { device -> CollectionDevice in
            let name = device.name.replacingOccurrences(of: "/", with: ":")
            let unique = (names[name]?.count ?? 0) > 1 ? "\(name) (\(device.id.uuidString.prefix(6)))" : name
            return CollectionDevice(id: device.id, name: unique.isEmpty ? device.id.uuidString : unique, enabled: device.enabled)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        guard normalized != collectionDevices else { return }
        collectionDevices = normalized
        collectionAnchor = max(collectionAnchor + 1, UInt64(Date().timeIntervalSince1970 * 1_000_000_000))
        TailMountCollection.domain.signalChanges()
    }

    private func ensureCollection() async throws {
        if collectionReady { return }
        if let task = collectionSetup { return try await task.value }
        let task = Task {
            try await self.register(domain: TailMountCollection.domain)
            await TailMountCollection.domain.resume()
            await self.collectionBroker.broker(exporting: self.collectionService) { _ in
                Task { await self.markCollectionUnavailable() }
            }
            guard await self.collectionBroker.ready() else { throw CoreError.serviceUnreachable }
            self.collectionReady = true
            logger.notice("Single TailMount Finder location ready without SSH")
        }
        collectionSetup = task
        defer { collectionSetup = nil }
        try await task.value
    }

    private func markCollectionUnavailable() { collectionReady = false }

    private func serviceForCollectionDevice(_ id: UUID) throws -> CoreService {
        guard collectionDevices.contains(where: { $0.id == id && $0.enabled }),
              let supervisor = supervisors[id] else { throw CoreError.serverUnreachable }
        return CoreService(supervisor: supervisor)
    }

    private func collectionChanges(since anchor: UInt64) async -> (UInt64, [Change]) {
        var latest = collectionAnchor
        var changes: [Change] = anchor < collectionAnchor ? collectionDevices.map { .update(item: $0.item) } : []
        for device in collectionDevices {
            guard let supervisor = supervisors[device.id] else { continue }
            if anchor == UInt64.max {
                latest = max(latest, await supervisor.currentAnchorWithoutConnecting())
                continue
            }
            let (deviceAnchor, deviceChanges) = await supervisor.changesWithoutConnecting(since: anchor)
            latest = max(latest, deviceAnchor)
            changes += deviceChanges.map {
                switch $0 {
                case .update(let item): .update(item: CollectionWire.map(item, device: device.id))
                case .delete(let id): .delete(itemId: TailMountCollection.identifier(device: device.id, item: id))
                }
            }
        }
        return (latest, changes)
    }

    /// Old per-device locations are removed only after the collection is ready.
    /// File Provider preserves any unuploaded local edits outside the old domain.
    public func migrateDeviceDomains() async throws {
        guard collectionReady else { throw CoreError.serviceUnreachable }
        let ids = Set(collectionDevices.map(\.id))
        for domain in await listDomains() where domain.id != TailMountCollection.id && ids.contains(domain.id) {
            let preserved = try await NSFileProviderManager.remove(domain, mode: .preserveDirtyUserData)
            if let preserved { logger.notice("Migration preserved unuploaded files at \(preserved.path)") }
            logger.notice("Migrated device location into TailMount: \(domain.displayName)")
        }
    }

    public func connect(config: ConnectionConfig) async throws {
        try await register(domain: config.domain)
        try await supervisor(for: config.domain).connect(config: config)
    }

    public func reconnect(config: ConnectionConfig) async throws {
        try await register(domain: config.domain)
        try await supervisor(for: config.domain).reconnect(config: config)
    }

    public func update(config: ConnectionConfig) async {
        await supervisors[config.id]?.update(config: config)
    }

    public func poll(domain: NSFileProviderDomain) async throws {
        if let supervisor = supervisors[domain.id] {
            try await supervisor.withSession { try await $0.pollAll() }
        } else {
            logger.error("Failed to poll missing supervisor: \(domain)")
        }
    }

    public func pause(domain: NSFileProviderDomain) async {
        if let supervisor = supervisors[domain.id] {
            await supervisor.pause()
        }
    }

    public func disable(domain: NSFileProviderDomain) async {
        if let task = pending[domain.id] {
            _ = try? await task.value
        }
        if collectionDevices.contains(where: { $0.id == domain.id }) {
            await supervisors.removeValue(forKey: domain.id)?.disable()
            updateCollection(rawCollectionDevices.map {
                $0.id == domain.id ? CollectionDevice(id: $0.id, name: $0.name, enabled: false) : $0
            })
            // Keep metadata and local edits until the device is re-enabled.
            return
        }
        if let supervisor = supervisors.removeValue(forKey: domain.id) {
            await supervisor.disable()
        } else {
            await removeDomain(domain)
        }
        deleteDomain(domain.id)
    }

    public func removeOrphanedDomains(enabledIds: Set<UUID>) async {
        for domain in await listDomains() {
            guard supervisors[domain.id] == nil, pending[domain.id] == nil,
                !enabledIds.contains(domain.id)
            else { continue }
            await removeDomain(domain)
            guard supervisors[domain.id] == nil, pending[domain.id] == nil
            else { continue }
            deleteDomain(domain.id)
            logger.notice("Removed orphaned domain: \(domain)")
        }
    }
}

/// The collection owns XPC; each SSH supervisor retains its own connection lifecycle.
private struct CollectionSessionBridge: XPCBroker, ExtensionController {
    func broker(exporting service: any CoreXPC & Sendable, onUnreachable: @escaping UnreachableHandler) async {}
    func ready() async -> Bool { true }
    func teardown() async {}
    func resume() async {}
    func suspend(reason: String, options: NSFileProviderManager.DisconnectionOptions) async {}
    func remove() async {}
    func retryUnreachable() async { TailMountCollection.domain.retryUnreachable() }
}
