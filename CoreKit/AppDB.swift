import Common
import FileProvider
import Foundation
import SwiftData

private let logger = Logger(category: "AppDB")

@ModelActor
public actor AppDB {
    public static let authenticationRequired = Notification.Name("app.tailmount.TailMount.authenticationRequired")
    public static let shared: AppDB = try! open()

    public static func getModelContainer(
        config: ModelConfiguration = ModelConfiguration()
    ) throws -> ModelContainer {
        let schema = Schema([
            ConnectionConfigModel.self, SettingsModel.self, EventModel.self,
        ])
        return try ModelContainer(
            for: schema,
            configurations: config
        )
    }

    public static func open(
        config: ModelConfiguration = ModelConfiguration()
    ) throws -> AppDB {
        return try AppDB(modelContainer: getModelContainer(config: config))
    }

    public func enabledIds() -> Set<UUID>? {
        let descriptor = FetchDescriptor<ConnectionConfigModel>(
            predicate: #Predicate { profile in
                profile.enabled
            }
        )
        guard let profiles = try? modelContext.fetch(descriptor) else {
            return nil
        }
        return Set(profiles.map(\.id))
    }

    public func configurationForDemand(id: UUID) async throws -> ConnectionConfig {
        // Read the latest settings, including a host key just approved in the UI.
        let context = ModelContext(modelContainer)
        guard let profile = try context.fetch(FetchDescriptor<ConnectionConfigModel>(
            predicate: #Predicate { $0.id == id }
        )).first else { throw CoreError.profileNotFound }
        do {
            let settings = try context.settings()
            try profile.validate(settings: settings)
            if profile.effectiveHostKey == nil { try await profile.resolveHostKey() }
            await Connections.shared.endHostKeyCheck(id: id)
            return try ConnectionConfig(from: profile, settings: settings)
        } catch {
            if error is ConnectionConfig.ValidationError || (error as? ConnectionError).map({
                switch $0 {
                case .hostKeyNotTrusted, .hostKeyChanged, .authenticationFailed, .invalidPrivateKey: true
                default: false
                }
            }) == true {
                NotificationCenter.default.post(name: Self.authenticationRequired, object: id)
            }
            throw error
        }
    }
}
