import Foundation

public struct TailscaleDeviceRecord: Codable, Equatable, Sendable, Identifiable {
    public var id: String { device.id }
    public let profileID: UUID
    public var device: TailscaleDevice
    public var excluded: Bool
    /// A removal candidate only. File Provider must confirm that no local
    /// changes remain before removing its domain or the associated profile.
    public var missingFromTailnet: Bool
}

public enum TailscaleRegistryError: Error, Equatable {
    case unsupportedVersion(Int)
    case duplicateIdentity
    case unknownDevice(String)
}

/// Keeps stable Tailscale IDs mapped to the UUIDs used by SSHadow's profiles,
/// Keychain entries, and File Provider domains. Never stores credentials.
public actor TailscaleDeviceRegistry {
    private struct State: Codable {
        var version = 1
        var records: [TailscaleDeviceRecord] = []
    }

    private let fileURL: URL?
    private var state: State

    public init(fileURL: URL? = nil) throws {
        self.fileURL = fileURL
        guard let fileURL else {
            state = State()
            return
        }
        do {
            let loaded = try JSONDecoder().decode(State.self, from: Data(contentsOf: fileURL))
            guard loaded.version == 1 else {
                throw TailscaleRegistryError.unsupportedVersion(loaded.version)
            }
            guard Set(loaded.records.map(\.id)).count == loaded.records.count,
                Set(loaded.records.map(\.profileID)).count == loaded.records.count,
                loaded.records.allSatisfy({ !$0.id.isEmpty })
            else { throw TailscaleRegistryError.duplicateIdentity }
            state = loaded
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            state = State()
        }
    }

    public func records() -> [TailscaleDeviceRecord] { state.records }

    @discardableResult
    public func reconcile(_ snapshot: TailscaleSnapshot) throws -> [TailscaleDeviceRecord] {
        guard snapshot.isRunning else { return state.records }
        var next = state
        let present = Set(snapshot.devices.map(\.id))
        if snapshot.canReconcileRemovals {
            for index in next.records.indices {
                next.records[index].missingFromTailnet = !present.contains(next.records[index].id)
            }
        }
        for device in snapshot.devices {
            if let index = next.records.firstIndex(where: { $0.id == device.id }) {
                // A sparse response must not erase the last usable endpoint.
                var updated = device
                if updated.host == nil {
                    updated.dnsName = next.records[index].device.dnsName
                    updated.addresses = next.records[index].device.addresses
                }
                next.records[index].device = updated
                next.records[index].missingFromTailnet = false
            } else if device.sshReachable == true, device.host != nil {
                next.records.append(
                    TailscaleDeviceRecord(
                        profileID: UUID(), device: device, excluded: false,
                        missingFromTailnet: false
                    ))
            }
        }
        next.records.sort { $0.id < $1.id }
        try commit(next)
        return state.records
    }

    public func setExcluded(_ excluded: Bool, for id: String) throws {
        var next = state
        guard let index = next.records.firstIndex(where: { $0.id == id })
        else { throw TailscaleRegistryError.unknownDevice(id) }
        next.records[index].excluded = excluded
        try commit(next)
    }

    private func commit(_ next: State) throws {
        if let fileURL {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            // Publish the in-memory state only after the atomic write succeeds.
            try encoder.encode(next).write(to: fileURL, options: .atomic)
        }
        state = next
    }
}
