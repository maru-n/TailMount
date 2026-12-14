import Common
import FileProvider
import Foundation
import SwiftData

private let logger = Logger(category: "CoreService")

final class CoreService: Sendable {
    private let supervisor: SessionSupervisor

    init(supervisor: SessionSupervisor) {
        self.supervisor = supervisor
    }
}

extension CoreService: CoreXPC {
    func handle(
        _ data: Data,
        reply: @escaping @Sendable (Data?, (any Error)?) -> Void
    ) {
        Task {
            do {
                reply(try await handle(data), nil)
            } catch {
                reply(nil, error)
            }
        }
    }

    func handle(
        _ data: Data,
        progressEndpoint: NSXPCListenerEndpoint,
        reply: @escaping @Sendable (Data?, (any Error)?) -> Void
    ) {
        Task {
            do {
                reply(
                    try await handle(data, progressEndpoint: progressEndpoint),
                    nil
                )
            } catch {
                reply(nil, error)
            }
        }
    }
}

extension CoreService {
    private func handle(_ data: Data) async throws -> Data {
        let request: CoreRequest
        do {
            request = try CoreRequest.decoded(from: data)
        } catch {
            logger.error("Failed to decode request: \(error)")
            return try CoreResult<Never>.failure(CoreError(from: error))
                .encoded()
        }
        logger.debug("<<<: \(request.shortDescription)")
        return try await handle(request)
    }

    private func handle(_ request: CoreRequest) async throws -> Data {
        switch request {
        case .currentAnchor(let request):
            if await supervisor.isOnDemand {
                return try CoreResult.success(
                    CurrentAnchorResponse(anchor: await supervisor.currentAnchorWithoutConnecting())
                ).encoded()
            }
            return try await respond { session in
                try await self.currentAnchor(session, request)
            }
        case .limits(let request):
            return try await respond { session in
                try await self.limits(session, request)
            }
        case .ignoreFilenames(let request):
            return try await respond { session in
                try await self.ignoreFilenames(session, request)
            }
        case .name(let request):
            return try await respond { session in
                try await self.name(session, request)
            }
        case .child(let request):
            return try await respond { session in
                try await self.child(session, request)
            }
        case .parent(let request):
            return try await respond { session in
                try await self.parent(session, request)
            }
        case .item(let request):
            return try await respond { session in
                try await self.item(session, request)
            }
        case .list(let request):
            if request.itemId == NSFileProviderItemIdentifier.trashContainer.rawValue,
                await supervisor.isOnDemand
            {
                return try CoreResult.success(ListResponse(fileInfos: [])).encoded()
            }
            return try await respond(connectIfNeeded: request.connectIfNeeded ?? true) { session in
                try await self.list(session, request)
            }
        case .setWatched(let request):
            if await supervisor.isOnDemand {
                return try CoreResult.success(SetWatchedResponse()).encoded()
            }
            return try await respond(connectIfNeeded: false) { session in
                try await self.setWatched(session, request)
            }
        case .changes(let request):
            if await supervisor.isOnDemand {
                let (anchor, changes) = await supervisor.changesWithoutConnecting(since: request.anchor)
                return try CoreResult.success(ChangesResponse(anchor: anchor, changes: changes)).encoded()
            }
            return try await respond { session in
                try await self.changes(session, request)
            }
        case .materializedItemsChanged(let request):
            if await supervisor.isOnDemand {
                return try CoreResult.success(MaterializedItemsChangedResponse()).encoded()
            }
            return try await respond(connectIfNeeded: false) { session in
                try await self.materializedItemsChanged(session, request)
            }
        case .setAttributes(let request):
            return try await respond { session in
                try await self.setAttributes(session, request)
            }
        case .createSymlink(let request):
            return try await respond { session in
                try await self.createSymlink(session, request)
            }
        case .createDirectory(let request):
            return try await respond { session in
                try await self.createDirectory(session, request)
            }
        case .move(let request):
            return try await respond { session in
                try await self.move(session, request)
            }
        case .removeFile(let request):
            return try await respond { session in
                try await self.removeFile(session, request)
            }
        case .removeDirectory(let request):
            return try await respond { session in
                try await self.removeDirectory(session, request)
            }
        }
    }

    private func currentAnchor(
        _ session: Session,
        _ request: CurrentAnchorRequest
    ) async throws -> CurrentAnchorResponse {
        await CurrentAnchorResponse(anchor: session.anchor)
    }

    private func limits(
        _ session: Session,
        _ request: LimitsRequest
    ) async throws -> LimitsResponse {
        await LimitsResponse(limits: session.limits)
    }

    private func ignoreFilenames(
        _ session: Session,
        _ request: IgnoreFilenamesRequest
    ) async throws -> IgnoreFilenamesResponse {
        await IgnoreFilenamesResponse(filenames: session.ignoreFilenames)
    }

    private func name(
        _ session: Session,
        _ request: NameRequest
    ) async throws -> NameResponse {
        let name = try await session.name(
            of: NSFileProviderItemIdentifier(request.itemId)
        )
        return NameResponse(name: name)
    }

    private func child(
        _ session: Session,
        _ request: ChildRequest
    ) async throws -> ChildResponse {
        let childId = try await session.child(
            of: NSFileProviderItemIdentifier(request.parentId),
            name: request.name
        )
        return ChildResponse(itemId: childId.rawValue)
    }

    private func parent(
        _ session: Session,
        _ request: ParentRequest
    ) async throws -> ParentResponse {
        let parentId = try await session.parent(
            of: NSFileProviderItemIdentifier(request.itemId)
        )
        return ParentResponse(itemId: parentId.rawValue)
    }

    private func item(
        _ session: Session,
        _ request: ItemRequest
    ) async throws -> ItemResponse {
        let item = try await session.item(
            for: NSFileProviderItemIdentifier(request.itemId)
        )
        return ItemResponse(item: item)
    }

    private func list(
        _ session: Session,
        _ request: ListRequest
    ) async throws -> ListResponse {
        let entries = try await session.list(
            for: NSFileProviderItemIdentifier(request.itemId)
        )
        return ListResponse(fileInfos: entries)
    }

    private func setWatched(
        _ session: Session,
        _ request: SetWatchedRequest
    ) async throws -> SetWatchedResponse {
        await session.setWatched(
            Set(request.itemIds.map { NSFileProviderItemIdentifier($0) })
        )
        return SetWatchedResponse()
    }

    private func changes(
        _ session: Session,
        _ request: ChangesRequest
    ) async throws -> ChangesResponse {
        let (anchor, changes) = await session.changes(
            since: request.anchor
        )
        return ChangesResponse(anchor: anchor, changes: changes)
    }

    private func materializedItemsChanged(
        _ session: Session,
        _ request: MaterializedItemsChangedRequest
    ) async throws -> MaterializedItemsChangedResponse {
        await session.refreshMaterialized()
        return MaterializedItemsChangedResponse()
    }

    private func setAttributes(
        _ session: Session,
        _ request: SetAttributesRequest
    ) async throws -> SetAttributesResponse {
        let item = try await session.setAttributes(
            for: NSFileProviderItemIdentifier(request.itemId),
            flags: request.flags,
            accessTime: request.accessTime,
            modifyTime: request.modifyTime,
            snapshot: request.snapshot
        )
        return SetAttributesResponse(item: item)
    }

    private func createSymlink(
        _ session: Session,
        _ request: CreateSymlinkRequest
    ) async throws -> CreateSymlinkResponse {
        let item = try await session.createSymlink(
            request.name,
            in: NSFileProviderItemIdentifier(request.parentId),
            target: request.target,
            snapshot: request.snapshot
        )
        return CreateSymlinkResponse(item: item)
    }

    private func createDirectory(
        _ session: Session,
        _ request: CreateDirectoryRequest
    ) async throws -> CreateDirectoryResponse {
        let item = try await session.createDirectory(
            request.name,
            in: NSFileProviderItemIdentifier(request.parentId),
            flags: request.flags,
            snapshot: request.snapshot
        )
        return CreateDirectoryResponse(item: item)
    }

    private func move(
        _ session: Session,
        _ request: MoveRequest
    ) async throws -> MoveResponse {
        let item = try await session.move(
            NSFileProviderItemIdentifier(request.itemId),
            to: NSFileProviderItemIdentifier(request.newParentId),
            name: request.newName,
            snapshot: request.snapshot
        )
        return MoveResponse(item: item)
    }

    private func removeFile(
        _ session: Session,
        _ request: RemoveFileRequest
    ) async throws -> RemoveFileResponse {
        try await session.removeFile(
            for: NSFileProviderItemIdentifier(request.itemId),
            baseRevision: request.baseRevision,
            snapshot: request.snapshot
        )
        return RemoveFileResponse()
    }

    private func removeDirectory(
        _ session: Session,
        _ request: RemoveDirectoryRequest
    ) async throws -> RemoveDirectoryResponse {
        try await session.removeDirectory(
            for: NSFileProviderItemIdentifier(request.itemId),
            baseRevision: request.baseRevision,
            snapshot: request.snapshot
        )
        return RemoveDirectoryResponse()
    }
}

extension CoreService {
    private func handle(
        _ data: Data,
        progressEndpoint: NSXPCListenerEndpoint
    ) async throws -> Data {
        let request: CoreProgressRequest
        do {
            request = try CoreProgressRequest.decoded(from: data)
        } catch {
            logger.error("Failed to decode request: \(error)")
            return try CoreResult<Never>
                .failure(CoreError(from: error))
                .encoded()
        }
        logger.debug("<<<: \(request.shortDescription)")
        return try await handle(request, progressEndpoint: progressEndpoint)
    }

    private func handle(
        _ request: CoreProgressRequest,
        progressEndpoint: NSXPCListenerEndpoint
    ) async throws -> Data {
        switch request {
        case .upload(let request):
            return try await respond { session in
                try await self.upload(
                    session,
                    request,
                    progressEndpoint: progressEndpoint
                )
            }
        case .download(let request):
            return try await respond { session in
                try await self.download(
                    session,
                    request,
                    progressEndpoint: progressEndpoint
                )
            }
        case .stream(let request):
            return try await respond { session in
                try await self.stream(
                    session,
                    request,
                    progressEndpoint: progressEndpoint
                )
            }
        }
    }

    private func upload(
        _ session: Session,
        _ request: UploadRequest,
        progressEndpoint: NSXPCListenerEndpoint
    ) async throws -> UploadResponse {
        let sync = XPCProgressPublisher(endpoint: progressEndpoint)
        let item = try await session.upload(
            request.name,
            to: NSFileProviderItemIdentifier(request.parentId),
            file: request.file,
            baseRevision: request.baseRevision,
            snapshot: request.snapshot,
            progress: sync.progress
        )
        await sync.confirmDelivery()
        return UploadResponse(item: item)
    }

    private func download(
        _ session: Session,
        _ request: DownloadRequest,
        progressEndpoint: NSXPCListenerEndpoint
    ) async throws -> DownloadResponse {
        let sync = XPCProgressPublisher(endpoint: progressEndpoint)
        let (url, item) = try await session.download(
            itemId: NSFileProviderItemIdentifier(request.itemId),
            progress: sync.progress
        )
        await sync.confirmDelivery()
        return DownloadResponse(url: url, item: item)
    }

    private func stream(
        _ session: Session,
        _ request: StreamRequest,
        progressEndpoint: NSXPCListenerEndpoint
    ) async throws -> StreamResponse {
        let sync = XPCProgressPublisher(endpoint: progressEndpoint)
        let (url, range) = try await session.stream(
            itemId: NSFileProviderItemIdentifier(request.itemId),
            range: request.range,
            progress: sync.progress
        )
        await sync.confirmDelivery()
        return StreamResponse(url: url, range: range)
    }
}

extension CoreService {
    private func respond<Response: Message>(
        connectIfNeeded: Bool = true,
        _ operation: @Sendable (Session) async throws -> Response
    ) async throws -> Data {
        let result: CoreResult<Response>
        do {
            result = .success(try await supervisor.withSession(connectIfNeeded: connectIfNeeded, operation))
        } catch {
            if let connectionError = error as? ConnectionError {
                switch connectionError {
                case .authenticationFailed, .invalidPrivateKey, .hostKeyChanged, .hostKeyNotTrusted:
                    result = .failure(.notAuthenticated)
                case .cancelled:
                    result = .failure(.userCancelled)
                default:
                    result = .failure(.serverUnreachable)
                }
            } else if error is ConnectionConfig.ValidationError {
                result = .failure(.notAuthenticated)
            } else {
                result = .failure(CoreError(from: error))
            }
        }
        logger.debug(">>>: \(result.shortDescription)")
        return try result.encoded()
    }
}
