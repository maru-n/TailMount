import Common
import FileProvider
import Synchronization
import UniformTypeIdentifiers

private let logger = Logger(category: "Extension")

public class Extension: NSObject, NSFileProviderReplicatedExtension,
    NSFileProviderPartialContentFetching, NSFileProviderServicing
{
    public typealias DomainURLLookup = (NSFileProviderItemIdentifier)
        async throws -> URL

    private let client: CoreClient
    private let localUrl: DomainURLLookup

    required public convenience init(domain: NSFileProviderDomain) {
        self.init(
            client: CoreClient.shared(for: domain),
            localUrl: { try await domain.manager.getUserVisibleURL(for: $0) }
        )
        logger.notice(
            "Init \(domain) "
                + "from \(Bundle.main.bundleURL.path(percentEncoded: false)) "
                + "(version \(SSHadow.version), build \(SSHadow.build))"
        )
    }

    init(client: CoreClient, localUrl: @escaping DomainURLLookup) {
        self.client = client
        self.localUrl = localUrl
        super.init()
    }

    public func invalidate() {}

    public func item(
        for itemIdentifier: NSFileProviderItemIdentifier,
        request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void
    ) -> Progress {
        withProgress { progress in
            try await self.item(
                for: itemIdentifier,
                request: request,
                progress: progress
            )
        } onSuccess: { item in
            completionHandler(item, nil)
        } onError: { error in
            completionHandler(nil, error)
        }
    }

    func item(
        for itemIdentifier: NSFileProviderItemIdentifier,
        request: NSFileProviderRequest,
        progress: Progress
    ) async throws -> NSFileProviderItem {
        logger.info("Item for \(itemIdentifier), request: \(request)")

        return try await progress.withChild {
            if itemIdentifier == .rootContainer || itemIdentifier == .workingSet {
                return SpecialItem(itemIdentifier: itemIdentifier)
            }

            return try await item(for: itemIdentifier)
        }
    }

    public func fetchContents(
        for itemIdentifier: NSFileProviderItemIdentifier,
        version requestedVersion: NSFileProviderItemVersion?,
        request: NSFileProviderRequest,
        completionHandler: @escaping (URL?, NSFileProviderItem?, Error?) -> Void
    ) -> Progress {
        withProgress { progress in
            try await self.fetchContents(
                for: itemIdentifier,
                version: requestedVersion,
                request: request,
                progress: progress
            )
        } onSuccess: { url, item in
            completionHandler(url, item, nil)
        } onError: { error in
            completionHandler(nil, nil, error)
        }
    }

    func fetchContents(
        for itemIdentifier: NSFileProviderItemIdentifier,
        version requestedVersion: NSFileProviderItemVersion?,
        request: NSFileProviderRequest,
        progress: Progress
    ) async throws -> (URL, NSFileProviderItem) {
        logger.info("Fetch contents of \(itemIdentifier), request: \(request)")

        let (url, item) = try await client.download(
            itemId: itemIdentifier,
            progress: progress
        )
        return (url, FPItem(item: item))
    }

    public func fetchPartialContents(
        for itemIdentifier: NSFileProviderItemIdentifier,
        version requestedVersion: NSFileProviderItemVersion,
        request: NSFileProviderRequest,
        minimalRange range: NSRange,
        aligningTo alignment: Int,
        options: NSFileProviderFetchContentsOptions = [],
        completionHandler:
            @escaping (
                URL?, NSFileProviderItem?, NSRange,
                NSFileProviderMaterializationFlags, (any Error)?
            ) -> Void
    ) -> Progress {
        withProgress { progress in
            try await self.fetchPartialContents(
                for: itemIdentifier,
                version: requestedVersion,
                request: request,
                minimalRange: range,
                aligningTo: alignment,
                options: options,
                progress: progress
            )
        } onSuccess: { url, item, range in
            completionHandler(url, item, range, [], nil)
        } onError: { error in
            completionHandler(nil, nil, range, [], error)
        }
    }

    func fetchPartialContents(
        for itemIdentifier: NSFileProviderItemIdentifier,
        version requestedVersion: NSFileProviderItemVersion,
        request: NSFileProviderRequest,
        minimalRange requestedRange: NSRange,
        aligningTo alignment: Int,
        options: NSFileProviderFetchContentsOptions = [],
        progress: Progress
    ) async throws -> (URL, NSFileProviderItem, NSRange) {
        logger.info(
            "Fetch partial contents of \(itemIdentifier), "
                + "request: \(request), " + "range: \(requestedRange), "
                + "alignment: \(alignment), " + "options: \(options)"
        )

        let item = try await item(for: itemIdentifier)

        progress.kind = .file
        progress.fileOperationKind = .downloading

        let (url, fetchedRange) = try await client.stream(
            itemId: itemIdentifier,
            range: requestedRange.asRange(),
            progress: progress
        )

        return (url, item, fetchedRange.asNSRange())
    }

    public func createItem(
        basedOn itemTemplate: NSFileProviderItem,
        fields: NSFileProviderItemFields,
        contents url: URL?,
        options: NSFileProviderCreateItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler:
            @escaping (
                NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?
            ) -> Void
    ) -> Progress {
        withProgress { progress in
            try await self.createItem(
                basedOn: itemTemplate,
                fields: fields,
                contents: url,
                options: options,
                request: request,
                progress: progress
            )
        } onSuccess: { item, fields, shouldFetchContent in
            completionHandler(item, fields, shouldFetchContent, nil)
        } onError: { error in
            completionHandler(nil, [], false, error)
        }
    }

    func createItem(
        basedOn item: NSFileProviderItem,
        fields: NSFileProviderItemFields,
        contents url: URL?,
        options: NSFileProviderCreateItemOptions = [],
        request: NSFileProviderRequest,
        progress: Progress
    ) async throws -> (NSFileProviderItem, NSFileProviderItemFields, Bool) {
        logger.info(
            "Create item \(item.desc), " + "fields: \(fields), "
                + "contents: \(String(describing: url)), "
                + "options: \(options)"
        )

        let parentId = item.parentItemIdentifier
        let filename = item.filename
        var itemId = item.itemIdentifier

        guard let type = item.contentType else {
            logger.fault("Failed to sync nil contentType: \(item.desc)")
            throw CoreError.cannotSynchronize
        }

        if type.conforms(to: .directory) {
            let expectedType =
                Item.Kind(directoryNamed: filename) == .package
                ? UTType(package: filename)
                : .folder
            if type.conforms(to: .package)
                != expectedType.conforms(to: .package)
            {
                logger.error(
                    "Failed to sync package/folder mismatch: \(item.desc), "
                        + "expected type: \(expectedType)"
                )
                throw CoreError.cannotSynchronize
            }
        }

        let snapshot = try await ignoreSnapshot(in: parentId)
        var remaining = fields.subtracting(.nameFields)
        let steps = progress.steps()

        if type.conforms(to: .symbolicLink),
            remaining.intersects(with: .writeFields),
            let target = item.symlinkTargetPath ?? nil
        {
            remaining.subtract([.fileSystemFlags, .contents])

            steps.add {
                let item = try await self.client.createSymlink(
                    parentId: parentId,
                    name: filename,
                    target: target,
                    snapshot: snapshot
                )
                itemId = item.id
            }
        } else if type.conforms(to: .data) || type.conforms(to: .package),
            remaining.intersects(with: .writeFields), let url = url
        {
            let fileSize = try FileManager.default.size(of: url)
            let limits = try await client.limits(for: parentId)
            let chunkSize = limits.maxWriteLength
            let fileTransferUnits = Int64(
                (fileSize + chunkSize - 1) / chunkSize
            )
            remaining.subtract(.contents)

            steps.add(weight: max(1, fileTransferUnits)) { subprogress in
                let item = try await self.client.upload(
                    parentId: parentId,
                    name: filename,
                    file: url,
                    baseRevision: nil,
                    snapshot: snapshot,
                    progress: subprogress
                )
                itemId = item.id
            }
        } else if type.conforms(to: .directory) {
            let fileSystemFlags =
                remaining.contains(.fileSystemFlags)
                ? item.fileSystemFlags ?? [] : []
            remaining.subtract([.fileSystemFlags])

            steps.add {
                let item = try await self.client.createDirectory(
                    parentId: parentId,
                    name: filename,
                    flags: .init(from: fileSystemFlags),
                    snapshot: snapshot
                )
                itemId = item.id
            }
        } else {
            logger.fault("Failed to sync: \(item.desc)")
            throw CoreError.cannotSynchronize
        }

        if remaining.intersects(with: .attrFields) {
            let attrs = remaining
            remaining.subtract(.attrFields)
            steps.add {
                let item = try await self.setAttributes(item, fields: attrs)
                itemId = item.id
            }
        }

        if !remaining.isEmpty {
            logger.fault("Unhandled fields: \(remaining)")
        }

        try await steps.execute()

        let item = try await self.item(for: itemId)
        return (item, [], false)
    }

    public func modifyItem(
        _ item: NSFileProviderItem,
        baseVersion version: NSFileProviderItemVersion,
        changedFields: NSFileProviderItemFields,
        contents newContents: URL?,
        options: NSFileProviderModifyItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler:
            @escaping (
                NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?
            ) -> Void
    ) -> Progress {
        withProgress { progress in
            try await self.modifyItem(
                item,
                baseVersion: version,
                changedFields: changedFields,
                contents: newContents,
                options: options,
                request: request,
                progress: progress
            )
        } onSuccess: { item, fields, shouldFetchContent in
            completionHandler(item, fields, shouldFetchContent, nil)
        } onError: { error in
            logger.error("Failed to modify item \(item.itemIdentifier)")
            completionHandler(nil, [], false, error)
        }
    }

    func modifyItem(
        _ item: NSFileProviderItem,
        baseVersion version: NSFileProviderItemVersion,
        changedFields: NSFileProviderItemFields,
        contents newContents: URL?,
        options: NSFileProviderModifyItemOptions = [],
        request: NSFileProviderRequest,
        progress: Progress
    ) async throws -> (NSFileProviderItem?, NSFileProviderItemFields, Bool) {
        logger.info(
            "Modify item \(item.desc), " + "fields: \(changedFields), "
                + "contents: \(String(describing: newContents)), "
                + "options: \(options), " + "request: \(request)"
        )

        if let route = TailMountCollection.parse(item.itemIdentifier.rawValue),
           TailMountCollection.isDeviceRoot(item.itemIdentifier.rawValue) {
            // Creating a child changes the virtual folder's timestamp locally.
            // Acknowledge metadata without trying to chmod a remote filesystem
            // root or leaving the synthetic folder in a permanent error state.
            guard changedFields.isSubset(of: .attrFields), newContents == nil else {
                throw CoreError.permissionDenied
            }
            let device = CollectionDevice(id: route.device, name: item.filename, enabled: true)
            return (FPItem(item: device.item), [], false)
        }

        var remaining = changedFields
        let steps = progress.steps()

        if remaining.intersects(with: .nameFields) {
            remaining.subtract(.nameFields)
            steps.add {
                let checkedParent =
                    item.parentId == .trashContainer
                    ? try await self.client.parent(of: item.itemIdentifier)
                    : item.parentId
                _ = try await self.client.move(
                    item.itemIdentifier,
                    toParent: item.parentId,
                    name: item.filename,
                    snapshot: self.ignoreSnapshot(in: checkedParent)
                )
            }
        }

        if remaining.intersects(with: .writeFields) {
            guard let newContents = newContents else {
                logger.fault("Missing URL for \(item.desc)")
                throw CocoaError(.fileReadUnsupportedScheme)
            }

            let fileSize = try size(of: newContents)
            let limits = try await client.limits(for: item.itemIdentifier)
            let chunkSize = limits.maxWriteLength
            let fileTransferUnits = Int64(
                (fileSize + chunkSize - 1) / chunkSize
            )
            remaining.subtract(.contents)

            steps.add(weight: max(1, fileTransferUnits)) { subprogress in
                _ = try await self.client.upload(
                    parentId: item.parentId,
                    name: item.filename,
                    file: newContents,
                    baseRevision: try Item.revision(
                        fromContentVersion: version.contentVersion
                    ),
                    snapshot: self.ignoreSnapshot(in: item.parentId),
                    progress: subprogress
                )
            }
        }

        if let ut = item.contentType, ut == .symbolicLink {
            remaining.subtract(.fileSystemFlags)
        }

        if remaining.intersects(with: .attrFields) {
            let attrs = remaining
            remaining.subtract(.attrFields)
            steps.add {
                _ = try await self.setAttributes(item, fields: attrs)
            }
        }

        if !remaining.isEmpty {
            logger.fault("Unhandled fields: \(remaining)")
        }

        try await steps.execute()

        let item = try await self.item(for: item.itemIdentifier)
        return (item, [], false)
    }

    public func deleteItem(
        identifier: NSFileProviderItemIdentifier,
        baseVersion version: NSFileProviderItemVersion,
        options: NSFileProviderDeleteItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @escaping (Error?) -> Void
    ) -> Progress {
        withProgress { progress in
            try await self.deleteItem(
                identifier: identifier,
                baseVersion: version,
                options: options,
                request: request,
                progress: progress
            )
        } onSuccess: {
            completionHandler(nil)
        } onError: { error in
            logger.error("Failed to delete item \(identifier)")
            completionHandler(error)
        }
    }

    func deleteItem(
        identifier: NSFileProviderItemIdentifier,
        baseVersion version: NSFileProviderItemVersion,
        options: NSFileProviderDeleteItemOptions = [],
        request: NSFileProviderRequest,
        progress: Progress
    ) async throws {
        logger.info(
            "Delete item \(identifier), " + "options: \(options), "
                + "request: \(request)"
        )
        return try await progress.withChild {
            let item: Item
            do {
                item = try await client.item(for: identifier)
            } catch CoreError.itemNotFound {
                logger.info("Already deleted: \(identifier)")
                return
            }
            let baseRevision = try Item.revision(
                fromContentVersion: version.contentVersion
            )
            let snapshot = try await ignoreSnapshot(in: item.parentId)
            if item.kind.isDirectory {
                try await client.removeDirectory(
                    for: identifier,
                    baseRevision: baseRevision,
                    snapshot: snapshot
                )
            } else {
                try await client.removeFile(
                    for: identifier,
                    baseRevision: baseRevision,
                    snapshot: snapshot
                )
            }
        }
    }

    public func materializedItemsDidChange() async {
        logger.info("Materialized items changed")
        do {
            try await client.materializedItemsChanged()
        } catch {
            logger.error("Failed to report materialized items: \(error)")
        }
    }

    public func enumerator(
        for containerItemIdentifier: NSFileProviderItemIdentifier,
        request: NSFileProviderRequest
    ) throws -> NSFileProviderEnumerator {
        logger.debug(
            "Enumerator for \(containerItemIdentifier), "
                + "request: \(request)"
        )
        return Enumerator(
            client: client,
            itemIdentifier: containerItemIdentifier,
            connectIfNeeded: request.isFileViewerRequest
        )
    }

    private func item(
        for identifier: NSFileProviderItemIdentifier,
    ) async throws(CoreError) -> FPItem {
        try await FPItem(item: client.item(for: identifier))
    }

    private func ignoreSnapshot(
        in parentId: NSFileProviderItemIdentifier?
    ) async throws(CoreError) -> IgnoreSnapshot? {
        guard let parentId, parentId != .trashContainer else { return nil }

        let filenames = try await client.ignoreFilenames(for: parentId)
        guard !filenames.isEmpty else { return nil }

        let root: URL
        let parent: URL
        do {
            root = try await localUrl(TailMountCollection.deviceRoot(containing: parentId) ?? .rootContainer)
            parent = try await localUrl(parentId)
        } catch {
            logger.error(
                "Failed to locate ignore files in \(parentId): \(error)"
            )
            return nil
        }

        let scoped = root.startAccessingSecurityScopedResource()
        defer { if scoped { root.stopAccessingSecurityScopedResource() } }
        guard
            let snapshot = IgnoreSnapshot.read(
                filenames,
                from: root,
                to: parent
            )
        else {
            logger.error(
                "Failed to locate ignore files: \(parent) is outside \(root)"
            )
            return nil
        }
        return snapshot
    }

    private func size(of file: URL) throws(CoreError) -> UInt64 {
        do {
            return try FileManager.default.size(of: file)
        } catch {
            logger.error("Failed to get size of \(file): \(error)")
            throw CoreError.cannotSynchronize
        }
    }

    private func setAttributes(
        _ item: NSFileProviderItem,
        fields: NSFileProviderItemFields
    ) async throws -> Item {
        try await client.setAttributes(
            for: client.child(of: item.parentId, name: item.filename),
            flags: fields.contains(.fileSystemFlags)
                ? .from(item.fileSystemFlags) : nil,
            accessTime: fields.contains(.lastUsedDate)
                ? item.lastUsedDate ?? nil : nil,
            modifyTime: fields.contains(.contentModificationDate)
                ? item.contentModificationDate ?? nil : nil,
            snapshot: ignoreSnapshot(in: item.parentId)
        )
    }

    public func supportedServiceSources(
        for itemIdentifier: NSFileProviderItemIdentifier,
        completionHandler:
            @escaping ([any NSFileProviderServiceSource]?, (any Error)?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        completionHandler([client], nil)
        progress.completedUnitCount = 1
        return progress
    }
}

private func withProgress<T>(
    progress: Progress = Progress(),
    _ perform: @escaping (Progress) async throws -> T,
    onSuccess: @escaping (T) -> Void,
    onError: @escaping (Error) -> Void,
    file: String = #fileID,
    line: Int = #line,
) -> Progress {
    let trace = StackTrace.capture(file: file, line: line)

    Task {
        do {
            let result = try await perform(progress)
            onSuccess(result)
        } catch {
            let coreError = CoreError(from: error)
            trace.log(logger, error: coreError)
            onError(coreError.asNSError)
        }
    }
    return progress
}
