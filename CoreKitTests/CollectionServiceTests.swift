import Common
import FileProvider
import Foundation
import TestKit
import Testing

@testable import CoreKit

private struct CollectionTestBridge: XPCBroker, ExtensionController {
    func broker(exporting service: any CoreXPC & Sendable, onUnreachable: @escaping UnreachableHandler) async {}
    func ready() async -> Bool { true }
    func teardown() async {}
    func resume() async {}
    func suspend(reason: String, options: NSFileProviderManager.DisconnectionOptions) async {}
    func remove() async {}
    func retryUnreachable() async {}
}

private actor RequestCounter {
    var count = 0
    func increment() { count += 1 }
}

struct CollectionServiceTests {
    @Test func browsingDeviceListDoesNotConnectAndDeviceRootsCannotBeDeleted() async throws {
        let device = CollectionDevice(id: UUID(), name: "Server", enabled: true)
        let count = RequestCounter()
        let service = CollectionService(devices: { [device] }, service: { _ in
            await count.increment()
            throw CoreError.serverUnreachable
        }, changes: { _ in (42, []) })
        let data = try await service.response(to: ListRequest(itemId: NSFileProviderItemIdentifier.rootContainer.rawValue, connectIfNeeded: false).wrapped.encoded())
        let list = try CoreResult<ListResponse>.decoded(from: data).get()
        #expect(list.fileInfos == [device.item])
        let item = try await service.response(to: ItemRequest(itemId: device.item.rawId).wrapped.encoded())
        #expect(try CoreResult<ItemResponse>.decoded(from: item).get().item == device.item)
        _ = try await service.response(to: CurrentAnchorRequest().wrapped.encoded())
        _ = try await service.response(to: ChangesRequest(anchor: 0).wrapped.encoded())
        await #expect(throws: CoreError.permissionDenied) {
            try await service.response(to: RemoveDirectoryRequest(itemId: device.item.rawId, baseRevision: 0, snapshot: nil).wrapped.encoded())
        }
        #expect(await count.count == 0)
    }

    @Test func reusedSystemEnumeratorCanOpenOneDeviceOnDemand() async throws {
        let sandbox = TestSandbox()
        try sandbox.createFile(at: "hello.txt", contents: "content")
        let config = try sandbox.config
        let count = RequestCounter()
        let supervisor = SessionSupervisor(domain: sandbox.domain,
            openSession: try await sandbox.sessionProvider(), xpc: CollectionTestBridge(),
            ext: CollectionTestBridge(), onStatusChange: { _ in })
        await supervisor.prepareOnDemand {
            await count.increment()
            return config
        }
        let device = CollectionDevice(id: sandbox.id, name: "Server", enabled: true)
        let service = CollectionService(devices: { [device] }, service: { _ in CoreService(supervisor: supervisor) }, changes: { _ in (0, []) })
        #expect(await count.count == 0)
        let data = try await service.response(to: ListRequest(itemId: device.item.rawId, connectIfNeeded: false).wrapped.encoded())
        let entries = try CoreResult<ListResponse>.decoded(from: data).get().fileInfos
        #expect(entries.map(\.name) == ["hello.txt"])
        let file = try #require(entries.first)
        #expect(file.rawParentId == device.item.rawId)
        #expect(TailMountCollection.parse(file.rawId)?.device == sandbox.id)
        #expect(await count.count == 1)
        await supervisor.disable()
    }

    @Test func namespaceRejectsCrossDeviceMovesAndPreservesPayloads() throws {
        let source = UUID(), destination = UUID()
        let id = TailMountCollection.identifier(device: source, item: "file")
        let other = TailMountCollection.identifier(device: destination)
        let move = MoveRequest(itemId: id, newParentId: other, newName: "file", snapshot: nil)
        #expect(throws: CoreError.featureUnsupported) {
            try CollectionWire.localRequest(move.wrapped.encoded(), device: source)
        }
        let upload = UploadRequest(parentId: TailMountCollection.identifier(device: source), name: "device/not-an-id/file.txt",
            file: URL(fileURLWithPath: "/tmp/source"), baseRevision: 7, chunkSize: 65536, snapshot: nil)
        let local = try CoreProgressRequest.decoded(from: CollectionWire.localRequest(upload.wrapped.encoded(), device: source))
        guard case .upload(let value) = local else { Issue.record("Expected upload"); return }
        #expect(value.parentId == NSFileProviderItemIdentifier.rootContainer.rawValue)
        #expect(value.name == upload.name)
        #expect(value.file == upload.file)
        #expect(value.baseRevision == 7)
        #expect(value.chunkSize == 65536)
    }

    @Test func identifiersSeparateIdenticalRemoteIds() {
        let a = UUID(), b = UUID()
        #expect(TailMountCollection.identifier(device: a, item: "same") != TailMountCollection.identifier(device: b, item: "same"))
        #expect(TailMountCollection.parse("device/not-a-uuid") == nil)
        #expect(TailMountCollection.parse("device/\(a)/") == nil)
        #expect(TailMountCollection.isDeviceRoot(TailMountCollection.identifier(device: a)))
    }

    @Test func repeatedRequestsKeepHostKeyConfirmationVisibleUntilApproved() async throws {
        let sandbox = TestSandbox()
        let config = try sandbox.config
        let count = RequestCounter()
        let supervisor = SessionSupervisor(domain: sandbox.domain,
            openSession: try await sandbox.sessionProvider(), xpc: CollectionTestBridge(),
            ext: CollectionTestBridge(), onStatusChange: { _ in })
        await supervisor.prepareOnDemand {
            await count.increment()
            throw ConnectionError.hostKeyNotTrusted(config.hostKey)
        }
        let device = CollectionDevice(id: sandbox.id, name: "Server", enabled: true)
        let service = CollectionService(devices: { [device] }, service: { _ in CoreService(supervisor: supervisor) }, changes: { _ in (0, []) })
        let request = try ListRequest(itemId: device.item.rawId, connectIfNeeded: false).wrapped.encoded()
        for _ in 0..<2 {
            let data = try await service.response(to: request)
            #expect(throws: CoreError.notAuthenticated) { try CoreResult<ListResponse>.decoded(from: data).get() }
        }
        #expect(await count.count == 1)
        await supervisor.prepareOnDemand { config }
        let data = try await service.response(to: request)
        #expect(try CoreResult<ListResponse>.decoded(from: data).get().fileInfos.isEmpty)
        await supervisor.disable()
    }
}
