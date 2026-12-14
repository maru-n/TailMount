import Foundation
import Testing

@testable import TailMountDiscovery

func discoveredSnapshot() async throws -> TailscaleSnapshot {
    try await TailscaleDiscovery(reader: FixedStatus(), prober: RecordingProbe()).refresh()
}

struct TailscaleRegistryTests {
    @Test func onlyReachableCandidatesReceiveProfileIDs() async throws {
        let registry = try TailscaleDeviceRegistry()
        let unchecked = try TailscaleSnapshot.decode(statusData())
        #expect(try await registry.reconcile(unchecked).isEmpty)
        let records = try await registry.reconcile(discoveredSnapshot())
        #expect(records.count == 1)
        #expect(records.first?.id == "n1")
    }

    @Test func renameIPChangeAndOfflineStateKeepProfileID() async throws {
        let registry = try TailscaleDeviceRegistry()
        let original = try await registry.reconcile(discoveredSnapshot())
        let renamed = try TailscaleSnapshot.decode(
            statusData(
                peers:
                    #""new-key":{"ID":"n1","HostName":"renamed","TailscaleIPs":["100.64.0.9"],"Online":false}"#
            ))
        let updated = try await registry.reconcile(renamed)
        #expect(updated.first?.profileID == original.first?.profileID)
        #expect(updated.first?.device.name == "renamed")
        #expect(updated.first?.device.host == "100.64.0.9")
        #expect(updated.first?.missingFromTailnet == false)
    }

    @Test func completeSnapshotMarksRemovalButKeepsProfileAndData() async throws {
        let registry = try TailscaleDeviceRegistry()
        let original = try await registry.reconcile(discoveredSnapshot())
        let missing = try await registry.reconcile(TailscaleSnapshot.decode(statusData(peers: "")))
        #expect(missing.count == 1)
        #expect(missing.first?.missingFromTailnet == true)
        #expect(missing.first?.profileID == original.first?.profileID)
        let returned = try await registry.reconcile(discoveredSnapshot())
        #expect(returned.first?.missingFromTailnet == false)
        #expect(returned.first?.profileID == original.first?.profileID)
    }

    @Test func disconnectedAndPartialSnapshotsPreserveRecords() async throws {
        let registry = try TailscaleDeviceRegistry()
        let original = try await registry.reconcile(discoveredSnapshot())
        let stopped = try TailscaleSnapshot.decode(statusData(state: "Stopped", peers: ""))
        #expect(try await registry.reconcile(stopped) == original)
        let partial = try TailscaleSnapshot.decode(statusData(peers: #""broken":{"ID":42}"#))
        #expect(try await registry.reconcile(partial) == original)
    }

    @Test func persistsIdentityAndExclusionAcrossRestarts() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("devices.json")
        let registry = try TailscaleDeviceRegistry(fileURL: file)
        let original = try await registry.reconcile(discoveredSnapshot())
        try await registry.setExcluded(true, for: "n1")
        let reopened = try TailscaleDeviceRegistry(fileURL: file)
        let records = try await reopened.reconcile(discoveredSnapshot())
        #expect(records.first?.profileID == original.first?.profileID)
        #expect(records.first?.excluded == true)
    }

    @Test func failedSaveDoesNotPublishNewState() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let blocker = directory.appendingPathComponent("not-a-directory")
        let registry = try TailscaleDeviceRegistry(
            fileURL: blocker.appendingPathComponent("devices.json"))
        try Data().write(to: blocker)
        let snapshot = try await discoveredSnapshot()
        await #expect(throws: (any Error).self) { try await registry.reconcile(snapshot) }
        #expect(await registry.records().isEmpty)
    }

    @Test func corruptStorageFailsInsteadOfResettingMappings() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let contents = Data("not json".utf8)
        try contents.write(to: file)
        #expect(throws: (any Error).self) { try TailscaleDeviceRegistry(fileURL: file) }
        #expect(try Data(contentsOf: file) == contents)
    }

    @Test func futureStorageVersionFailsWithoutOverwriting() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(#"{"version":2,"records":[]}"#.utf8).write(to: file)
        #expect(throws: TailscaleRegistryError.unsupportedVersion(2)) {
            try TailscaleDeviceRegistry(fileURL: file)
        }
    }
}
