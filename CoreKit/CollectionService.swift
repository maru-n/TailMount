import Common
import FileProvider
import Foundation

private let logger = Logger(category: "CollectionService")

/// Routes the single Finder domain to the existing per-device SSH services.
final class CollectionService: CoreXPC, Sendable {
    typealias Devices = @Sendable () async -> [CollectionDevice]
    typealias Service = @Sendable (UUID) async throws -> CoreService
    typealias Changes = @Sendable (UInt64) async -> (UInt64, [Change])
    private let devices: Devices
    private let service: Service
    private let changes: Changes

    init(devices: @escaping Devices, service: @escaping Service, changes: @escaping Changes) {
        self.devices = devices
        self.service = service
        self.changes = changes
    }

    func handle(_ data: Data, reply: @escaping @Sendable (Data?, (any Error)?) -> Void) {
        Task {
            do { reply(try await response(to: data), nil) }
            catch { reply(try? CoreResult<Never>.failure(CoreError(from: error)).encoded(), nil) }
        }
    }

    func handle(_ data: Data, progressEndpoint: NSXPCListenerEndpoint,
                reply: @escaping @Sendable (Data?, (any Error)?) -> Void) {
        Task {
            do {
                let request = try CoreProgressRequest.decoded(from: data)
                let identifier: String
                switch request {
                case .upload(let value): identifier = value.parentId
                case .download(let value): identifier = value.itemId
                case .stream(let value): identifier = value.itemId
                }
                guard let route = TailMountCollection.parse(identifier) else { throw CoreError.permissionDenied }
                reply(try await forward(data, to: route.device, progressEndpoint: progressEndpoint), nil)
            } catch {
                reply(try? CoreResult<Never>.failure(CoreError(from: error)).encoded(), nil)
            }
        }
    }

    func response(to data: Data) async throws -> Data {
        let request = try CoreRequest.decoded(from: data)
        if case .list(let value) = request {
            logger.info("List requested in TailMount: \(value.itemId), initial viewer flag: \(String(describing: value.connectIfNeeded))")
        }
        switch request {
        case .currentAnchor:
            let (anchor, _) = await changes(UInt64.max)
            return try CoreResult.success(CurrentAnchorResponse(anchor: anchor)).encoded()
        case .changes(let value):
            let (anchor, values) = await changes(value.anchor)
            return try CoreResult.success(ChangesResponse(anchor: anchor, changes: values)).encoded()
        case .setWatched:
            return try CoreResult.success(SetWatchedResponse()).encoded()
        case .materializedItemsChanged:
            return try CoreResult.success(MaterializedItemsChangedResponse()).encoded()
        case .list(let value) where value.itemId == NSFileProviderItemIdentifier.rootContainer.rawValue:
            return try CoreResult.success(ListResponse(fileInfos: await devices().map(\.item))).encoded()
        case .list(let value) where value.itemId == NSFileProviderItemIdentifier.trashContainer.rawValue:
            return try CoreResult.success(ListResponse(fileInfos: [])).encoded()
        case .child(let value) where value.parentId == NSFileProviderItemIdentifier.rootContainer.rawValue:
            guard let device = await devices().first(where: { $0.name == value.name }) else { throw CoreError.itemNotFound }
            return try CoreResult.success(ChildResponse(itemId: device.item.rawId)).encoded()
        case .ignoreFilenames(let value) where value.itemId == nil || value.itemId == NSFileProviderItemIdentifier.rootContainer.rawValue:
            return try CoreResult.success(IgnoreFilenamesResponse(filenames: [])).encoded()
        default: break
        }

        let identifier: String?
        switch request {
        case .limits(let value): identifier = value.itemId
        case .ignoreFilenames(let value): identifier = value.itemId
        case .name(let value): identifier = value.itemId
        case .child(let value): identifier = value.parentId
        case .parent(let value): identifier = value.itemId
        case .item(let value): identifier = value.itemId
        case .list(let value): identifier = value.itemId
        case .setAttributes(let value): identifier = value.itemId
        case .createSymlink(let value): identifier = value.parentId
        case .createDirectory(let value): identifier = value.parentId
        case .move(let value): identifier = value.itemId
        case .removeFile(let value): identifier = value.itemId
        case .removeDirectory(let value): identifier = value.itemId
        default: identifier = nil
        }
        guard let identifier, let route = TailMountCollection.parse(identifier),
              let device = await devices().first(where: { $0.id == route.device })
        else { throw CoreError.permissionDenied }

        if TailMountCollection.isDeviceRoot(identifier) {
            switch request {
            case .item:
                return try CoreResult.success(ItemResponse(item: device.item)).encoded()
            case .name:
                return try CoreResult.success(NameResponse(name: device.name)).encoded()
            case .parent:
                return try CoreResult.success(ParentResponse(itemId: NSFileProviderItemIdentifier.rootContainer.rawValue)).encoded()
            case .move, .removeFile, .removeDirectory, .setAttributes:
                throw CoreError.permissionDenied
            default: break
            }
        }
        guard device.enabled else { throw CoreError.serverUnreachable }
        return try await forward(data, to: route.device)
    }

    private func forward(_ data: Data, to device: UUID,
                         progressEndpoint: NSXPCListenerEndpoint? = nil) async throws -> Data {
        let rewritten = try CollectionWire.localRequest(data, device: device)
        let target = try await service(device)
        let response: Data = try await withCheckedThrowingContinuation { continuation in
            let reply: @Sendable (Data?, (any Error)?) -> Void = { value, error in
                if let error { continuation.resume(throwing: error) }
                else if let value { continuation.resume(returning: value) }
                else { continuation.resume(throwing: CoreError.serviceUnreachable) }
            }
            if let progressEndpoint { target.handle(rewritten, progressEndpoint: progressEndpoint, reply: reply) }
            else { target.handle(rewritten, reply: reply) }
        }
        return try CollectionWire.collectionResponse(response, device: device)
    }
}

/// Only protocol identifier fields are rewritten. Names, paths, file URLs,
/// content, versions, and progress endpoints remain owned by the existing RPCs.
enum CollectionWire {
    private static let identifiers: Set<String> = ["itemId", "parentId", "newParentId", "rawId", "rawParentId"]

    static func localRequest(_ data: Data, device: UUID) throws -> Data {
        try transform(data, demand: true) { identifier in
            guard let route = TailMountCollection.parse(identifier), route.device == device else {
                // A cross-device move must never accidentally rename or delete
                // a file on the source server. Finder can copy between devices.
                throw CoreError.featureUnsupported
            }
            return route.item
        }
    }

    static func collectionResponse(_ data: Data, device: UUID) throws -> Data {
        try transform(data) { TailMountCollection.identifier(device: device, item: $0) }
    }

    static func map(_ item: Item, device: UUID) -> Item {
        Item(id: TailMountCollection.identifier(device: device, item: item.rawId),
             parentId: item.rawParentId.map { TailMountCollection.identifier(device: device, item: $0) },
             name: item.name, kind: item.kind, size: item.size, flags: item.flags,
             accessTime: item.accessTime, modifyTime: item.modifyTime, createTime: item.createTime,
             revision: item.revision, enumeratedAt: item.enumeratedAt)
    }

    private static func transform(_ data: Data, demand: Bool = false,
                                  identifier: (String) throws -> String) throws -> Data {
        func visit(_ value: Any) throws -> Any {
            if let array = value as? [Any] { return try array.map(visit) }
            guard let dictionary = value as? [String: Any] else { return value }
            return try dictionary.mapValuesWithKey { key, value in
                if identifiers.contains(key), let string = value as? String { return try identifier(string) }
                // A system-created enumerator can be reused when Finder later
                // opens a folder. Its original isFileViewerRequest is not a gate.
                if demand, key == "connectIfNeeded" { return true }
                return try visit(value)
            }
        }
        return try JSONSerialization.data(withJSONObject: visit(JSONSerialization.jsonObject(with: data)))
    }
}

private extension Dictionary where Key == String, Value == Any {
    func mapValuesWithKey(_ transform: (String, Any) throws -> Any) rethrows -> [String: Any] {
        var result: [String: Any] = [:]
        for (key, value) in self { result[key] = try transform(key, value) }
        return result
    }
}
