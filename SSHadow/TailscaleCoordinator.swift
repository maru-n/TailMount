import Common
import CoreKit
import Foundation
import SwiftData

private let logger = Logger(category: "TailscaleCoordinator")

@MainActor
@Observable
final class TailscaleCoordinator {
    static let shared = TailscaleCoordinator()
    private(set) var status = "Checking Tailscale…"
    private(set) var refreshing = false
    private var task: Task<Void, Never>?
    private var prepared: Set<UUID> = []
    private var registry: TailscaleDeviceRegistry?
    @ObservationIgnored private lazy var db = AppDB(modelContainer: SSHadowApp.modelContainer)

    func start() {
        guard task == nil else { return }
        task = Task {
            await prepareEnabledProfiles()
            while !Task.isCancelled {
                await refresh()
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
            }
        }
    }

    func refresh() async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        do {
            if registry == nil {
                registry = try TailscaleDeviceRegistry(
                    fileURL: SSHadow.groupUrl.appending(path: "tailscale-devices.json")
                )
            }
            guard let registry else { return }
            let settings = try SSHadowApp.modelContainer.mainContext.settings()
            let discovery = TailscaleDiscovery(reader: TailscaleCLI(customPath: settings.tailscaleCLIPath))
            let snapshot = try await discovery.refresh(portOverrides: db.tailscalePortOverrides())
            let records = try await registry.reconcile(snapshot)
            try await db.stageTailscaleProfiles(records, registerAutomatically: true)
            await prepareEnabledProfiles()
            status = snapshot.isRunning
                ? "Tailscale: Connected · \(snapshot.devices.filter(\.online).count) online"
                : "Tailscale: Disconnected"
            logger.notice("Discovery refreshed: \(records.count) saved devices; no SSH authentication")
        } catch {
            status = "Tailscale: Unavailable · saved devices retained"
            logger.error("Discovery failed; saved devices retained: \(error)")
        }
    }

    private func prepareEnabledProfiles() async {
        do {
            let profiles = try SSHadowApp.modelContainer.mainContext.fetch(FetchDescriptor<ConnectionConfigModel>())
            try await DomainRegistry.shared.configureCollection(devices: profiles.map {
                CollectionDevice(id: $0.id, name: $0.displayName, enabled: $0.enabled)
            })
            for profile in profiles where profile.enabled && !prepared.contains(profile.id) {
                let id = profile.id
                do {
                    try await DomainRegistry.shared.prepareOnDemand(domain: profile.domain) {
                        try await AppDB.shared.configurationForDemand(id: id)
                    }
                    prepared.insert(id)
                } catch {
                    logger.error("Finder registration failed for \(profile.displayName): \(error)")
                }
            }
            try await DomainRegistry.shared.migrateDeviceDomains()
        } catch {
            logger.error("Failed to read saved devices: \(error)")
        }
    }

    func disconnectAll() async {
        let profiles = (try? SSHadowApp.modelContainer.mainContext.fetch(
            FetchDescriptor<ConnectionConfigModel>()
        )) ?? []
        for profile in profiles { await profile.pause() }
    }
}
