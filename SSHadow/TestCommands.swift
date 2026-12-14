import AppKit
import Common
import CoreKit
import SwiftData
import SwiftUI

private let logger = Logger(category: "TestCommands")

final class TestCommands {
    struct Error: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static let enabled = ProcessInfo.processInfo.arguments.contains(
        "-enableTestCommands"
    )

    static let notification = Notification.Name("app.tailmount.TailMount.command")

    init() {
        DistributedNotificationCenter.default().addObserver(
            forName: Self.notification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self else { return }
            let object = notification.object
            Task { @MainActor in
                do {
                    try await self.handle(Self.params(from: object))
                } catch {
                    logger.error(
                        "Failed to handle \(String(describing: object)): \(error.localizedDescription)"
                    )
                }
            }
        }
        logger.notice("Test commands enabled")
    }

    private static func params(from object: Any?) throws -> [String: Param] {
        guard let string = object as? String else {
            throw Error(message: "invalid command")
        }
        return try JSONDecoder().decode(
            [String: Param].self,
            from: Data(string.utf8)
        )
    }

    private func handle(_ params: [String: Param]) async throws {
        logger.notice("Handle \(params)")
        let command = try params.required("command")
        switch command {
        case "register":
            let profile = try config(for: params.required("name"))
            try await DomainRegistry.shared.register(domain: profile.domain)
        case "enable":
            try await enable(name: params.required("name"))
        case "disable":
            try await disable(name: params.required("name"))
        case "pause":
            try await pause(name: params.required("name"))
        case "poll":
            try await poll(name: params.required("name"))
        case "trust-host-key":
            try await trustHostKey(name: params.required("name"))
        case "create":
            try await create(
                name: params.required("name"),
                host: params.required("host"),
                port: params.int("port").map({
                    guard let port = UInt16(exactly: $0) else {
                        throw Error(message: "invalid port: \($0)")
                    }
                    return port
                }),
                user: params.string("user"),
                path: params.string("path"),
                key: params.required("key"),
                ignoreFilenames: params.strings("ignore_filenames"),
            )
        case "settings":
            try updateSettings(params)
        case "delete":
            try await delete(name: params.required("name"))
        case "delete-all":
            try await deleteAll(prefix: params.required("prefix"))
        case "open":
            OpensRequestedWindows.request(id: try params.required("window"))
        case "quit":
            NSApp.terminate(nil)
        default:
            throw Error(message: "unknown command: \"\(command)\"")
        }
    }

    private func enable(name: String) async throws {
        try await config(for: name).enable()
    }

    private func disable(name: String) async throws {
        try await config(for: name).disable()
    }

    private func pause(name: String) async throws {
        try await config(for: name).pause()
    }

    private func poll(name: String) async throws {
        try await config(for: name).poll()
    }

    private func trustHostKey(name: String) async throws {
        let config = try config(for: name)
        switch Connections.shared.status(for: config.id) {
        case .offline(.failed(.hostKeyChanged(let key))), .offline(.failed(.hostKeyNotTrusted(let key))):
            config.trustHostKey(key)
            await config.enable()
        default:
            throw Error(message: "\"\(name)\" has no host key awaiting confirmation")
        }
    }

    private func create(
        name: String,
        host: String,
        port: UInt16?,
        user: String?,
        path: String?,
        key: String,
        ignoreFilenames: [String]?,
    ) async throws {
        let config = ConnectionConfigModel(
            name: name,
            host: host,
            port: port,
            user: user,
            path: path,
            authMethod: .privateKey,
            bookmark: try bookmark(forPrivateKeyAt: key),
            ignoreFilenames: ignoreFilenames
        )

        let context = SSHadowApp.modelContainer.mainContext
        for existing in try configs(named: name) {
            await context.delete(connectionConfig: existing)
        }
        context.insert(config)
        try context.save()
        logger.notice("Profile created: \(config)")
    }

    private func updateSettings(_ params: [String: Param]) throws {
        let context = SSHadowApp.modelContainer.mainContext
        let settings = try context.settings()
        switch params["check_every"] {
        case nil:
            break
        case .string("default"):
            settings.pollFrequency = .automatic(intervalSeconds: nil)
        case .string("manual"):
            settings.pollFrequency = .manual
        case .int(let seconds):
            settings.pollFrequency = .automatic(intervalSeconds: seconds)
        case let other?:
            throw Error(message: "invalid check_every: \(other)")
        }
        switch params["ignore_filenames"] {
        case nil:
            break
        case .string("default"):
            settings.ignoreFilenames = nil
        case .strings(let filenames):
            settings.ignoreFilenames = filenames
        case let other?:
            throw Error(message: "invalid ignore_filenames: \(other)")
        }
        try context.save()
        for config in try context.fetch(FetchDescriptor<ConnectionConfigModel>()) {
            config.submitLiveSettings(settings: settings)
        }
        logger.notice("Settings updated")
    }

    private func delete(name: String) async throws {
        let context = SSHadowApp.modelContainer.mainContext
        await context.delete(connectionConfig: try config(for: name))
        try context.save()
    }

    private func deleteAll(prefix: String) async throws {
        let context = SSHadowApp.modelContainer.mainContext
        let configs = try context.fetch(FetchDescriptor<ConnectionConfigModel>())
            .filter { $0.name?.hasPrefix(prefix) == true }
        for config in configs {
            await context.delete(connectionConfig: config)
        }
        try context.save()
        logger.notice("Deleted \(configs.count) profiles named \(prefix)*")
    }

    private func bookmark(forPrivateKeyAt path: String) throws -> Data {
        do {
            return try URL(filePath: path).bookmarkData(
                options: .withSecurityScope,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
        } catch {
            throw Error(
                message: "can't access private key \"\(path)\": "
                    + error.localizedDescription
            )
        }
    }

    private func config(for name: String) throws -> ConnectionConfigModel {
        guard let config = try configs(named: name).first else {
            throw Error(message: "missing config named: \"\(name)\"")
        }
        return config
    }

    private func configs(named name: String) throws -> [ConnectionConfigModel] {
        try SSHadowApp.modelContainer.mainContext.fetch(
            FetchDescriptor<ConnectionConfigModel>(
                predicate: #Predicate { $0.name == name }
            )
        )
    }
}

private enum Param: Decodable {
    case string(String)
    case strings([String])
    case int(Int)

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(Int.self) {
            self = .int(value)
        } else if let values = try? container.decode([String].self) {
            self = .strings(values)
        } else {
            self = .string(try container.decode(String.self))
        }
    }
}

extension [String: Param] {
    fileprivate func required(_ name: String) throws -> String {
        guard let value = try string(name) else {
            throw TestCommands.Error(message: "missing parameter: \"\(name)\"")
        }
        return value
    }

    fileprivate func string(_ name: String) throws -> String? {
        switch self[name] {
        case nil: nil
        case .string(let value): value.isEmpty ? nil : value
        default:
            throw TestCommands.Error(
                message: "parameter \"\(name)\" must be a string"
            )
        }
    }

    fileprivate func int(_ name: String) throws -> Int? {
        switch self[name] {
        case nil: nil
        case .int(let value): value
        default:
            throw TestCommands.Error(
                message: "parameter \"\(name)\" must be a number"
            )
        }
    }

    fileprivate func strings(_ name: String) throws -> [String]? {
        switch self[name] {
        case nil: nil
        case .strings(let values): values
        default:
            throw TestCommands.Error(
                message: "parameter \"\(name)\" must be a list"
            )
        }
    }
}
