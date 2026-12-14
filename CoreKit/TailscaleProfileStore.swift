import Foundation
import SwiftData

extension AppDB {
    /// Stages candidates using the existing profile and credential model.
    /// Automatic registration enables new candidates without trusting keys or
    /// opening SSH. Existing user choices and credentials are preserved.
    public func stageTailscaleProfiles(
        _ records: [TailscaleDeviceRecord], registerAutomatically: Bool = false
    ) throws {
        guard Set(records.map(\.id)).count == records.count,
            Set(records.map(\.profileID)).count == records.count
        else { throw TailscaleProfileStoreError.duplicateIdentity }
        let profiles = try modelContext.fetch(FetchDescriptor<ConnectionConfigModel>())
        var byID = Dictionary(uniqueKeysWithValues: profiles.map { ($0.id, $0) })
        // Validate the entire batch before making changes to the SwiftData context.
        for record in records where !record.excluded && !record.missingFromTailnet {
            if let existing = byID[record.profileID], existing.tailscaleDeviceID != record.id {
                throw TailscaleProfileStoreError.identityConflict(record.id)
            }
            if profiles.contains(where: {
                $0.tailscaleDeviceID == record.id && $0.id != record.profileID
            }) {
                throw TailscaleProfileStoreError.identityConflict(record.id)
            }
        }
        do {
            for record in records where !record.excluded && !record.missingFromTailnet {
                guard let host = record.device.host else { continue }
                if let existing = byID[record.profileID] {
                    // User, port, path, authentication and saved host keys remain
                    // owned by the existing profile, never by a discovery result.
                    existing.name = record.device.name
                    existing.host = host
                } else {
                    let profile = ConnectionConfigModel(
                        id: record.profileID, name: record.device.name,
                        enabled: registerAutomatically, host: host, authMethod: .none
                    )
                    profile.tailscaleDeviceID = record.id
                    modelContext.insert(profile)
                    byID[profile.id] = profile
                }
            }
            try modelContext.save()
        } catch {
            modelContext.rollback()
            throw error
        }
    }

    public func tailscalePortOverrides() throws -> [String: UInt16] {
        let profiles = try modelContext.fetch(FetchDescriptor<ConnectionConfigModel>())
        var overrides: [String: UInt16] = [:]
        for profile in profiles {
            if let id = profile.tailscaleDeviceID { overrides[id] = profile.effectivePort }
        }
        return overrides
    }
}

public enum TailscaleProfileStoreError: Error {
    case duplicateIdentity
    case identityConflict(String)
}
