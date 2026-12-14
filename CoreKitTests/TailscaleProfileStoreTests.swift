import Foundation
import FileProvider
import SwiftData
import Testing

@testable import CoreKit

struct TailscaleProfileStoreTests {
    @Test func stagesProfilesWithoutEnablingOrTrustingHosts() async throws {
        let db = try AppDB.open(config: ModelConfiguration(isStoredInMemoryOnly: true))
        let record = TailscaleDeviceRecord(
            profileID: UUID(),
            device: TailscaleDevice(
                id: "node", name: "server", dnsName: "server.test", addresses: [], online: true),
            excluded: false, missingFromTailnet: false
        )
        try await db.stageTailscaleProfiles([record])
        try await db.stageTailscaleProfiles([record])
        try await db.checkStagedProfile(record)
    }

    @Test func userOverrideWinsOverGlobalDefault() {
        let settings = SettingsModel()
        settings.defaultSSHUser = "remote-user"
        let profile = ConnectionConfigModel(host: "server.test")
        #expect(profile.effectiveUser(settings: settings) == "remote-user")
        profile.user = "device-user"
        #expect(profile.effectiveUser(settings: settings) == "device-user")
    }

    @Test func automaticallyEnablesNewCandidatesButKeepsUserDisabledChoices() async throws {
        let db = try AppDB.open(config: ModelConfiguration(isStoredInMemoryOnly: true))
        let record = TailscaleDeviceRecord(
            profileID: UUID(),
            device: TailscaleDevice(id: "node", name: "server", dnsName: "server.test", addresses: [], online: true),
            excluded: false, missingFromTailnet: false
        )
        try await db.stageTailscaleProfiles([record], registerAutomatically: true)
        try await db.checkAutomaticProfile(record)
    }
}

extension AppDB {
    fileprivate func checkAutomaticProfile(_ record: TailscaleDeviceRecord) throws {
        let profile = try #require(modelContext.fetch(FetchDescriptor<ConnectionConfigModel>()).first)
        #expect(profile.enabled)
        #expect(profile.effectiveHostKey == nil)
        #expect(!profile.domain.supportsSyncingTrash)
        profile.enabled = false
        try modelContext.save()
        try stageTailscaleProfiles([record], registerAutomatically: true)
        #expect(!profile.enabled)
    }
    fileprivate func checkStagedProfile(_ record: TailscaleDeviceRecord) throws {
        let profiles = try modelContext.fetch(FetchDescriptor<ConnectionConfigModel>())
        #expect(profiles.count == 1)
        let profile = try #require(profiles.first)
        #expect(profile.id == record.profileID)
        #expect(profile.tailscaleDeviceID == record.id)
        #expect(!profile.enabled)
        #expect(profile.hostKey == nil)
        #expect(profile.user == nil)
        #expect(profile.path == nil)
        #expect(profile.authMethod == .none)
        profile.user = "custom"
        profile.port = 2222
        profile.path = "/"
        try stageTailscaleProfiles([record])
        #expect(profile.user == "custom")
        #expect(profile.port == 2222)
        #expect(profile.path == "/")
    }
}
