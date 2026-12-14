import Common
import FileProvider
import SwiftData
import SwiftRussh

private let logger = Logger(category: "ConnectionConfigModel")

@Model
public class ConnectionConfigModel: CustomStringConvertible {
    public enum AuthMethod: Codable, CustomStringConvertible, Sendable {
        case password
        case privateKey
        case none

        public var description: String {
            switch self {
            case .password:
                return ".password"
            case .privateKey:
                return ".privateKey"
            case .none:
                return ".none"
            }
        }
    }

    @Attribute(.unique) public var id: UUID
    public var name: String?
    public var enabled: Bool
    public var host: String
    public var port: UInt16?
    public var user: String?
    public var path: String?
    public var authMethod: AuthMethod
    public var bookmark: Data?
    public var ignoreFilenames: [String]?
    public var hostKey: String?
    public var tailscaleDeviceID: String?

    public init(
        id: UUID = UUID(),
        name: String? = nil,
        enabled: Bool = false,
        host: String = "",
        port: UInt16? = nil,
        user: String? = nil,
        path: String? = nil,
        authMethod: AuthMethod = .password,
        bookmark: Data? = nil,
        ignoreFilenames: [String]? = nil,
    ) {
        self.id = id
        self.name = name
        self.enabled = enabled
        self.host = host
        self.port = port
        self.user = user
        self.path = path
        self.authMethod = authMethod
        self.bookmark = bookmark
        self.ignoreFilenames = ignoreFilenames
    }

    // MARK: - Effective Values

    public var socket: String {
        var result = "\(host)"
        if let port = port, port != 22 {
            result += ":\(port)"
        }
        return result
    }

    public var url: String {
        var result = "\(effectiveUser)@\(socket)"
        if !effectivePath.isEmpty {
            result += ":\(effectivePath)"
        }
        return result
    }

    public var sshCommand: String {
        var result = "ssh"
        if effectivePort != 22 {
            result += " -p \(effectivePort)"
        }
        return result + " \(effectiveUser)@\(host)"
    }

    public var displayName: String {
        host.isEmpty ? "New Connection" : name ?? url
    }

    public var effectivePort: UInt16 {
        port ?? 22
    }

    public var effectiveUser: String {
        user ?? (try? globalSettings().effectiveDefaultSSHUser) ?? NSUserName()
    }

    public func effectiveUser(settings: SettingsModel) -> String {
        user ?? settings.effectiveDefaultSSHUser
    }

    public var effectivePath: String {
        let p = path ?? ""
        return p.count > 1 && p.hasSuffix("/") ? String(p.dropLast()) : p
    }

    public func effectiveIgnoreFilenames(
        settings: SettingsModel
    ) -> [String] {
        ignoreFilenames ?? settings.effectiveIgnoreFilenames
    }

    public var description: String {
        let fields = [
            "id: \(id)",
            "name: \(name ?? "-")",
            "enabled: \(enabled)",
            "url: \(url)",
            "authMethod: \(authMethod)",
            "ignoreFilenames: \(ignoreFilenames.map(String.init(describing:)) ?? "default")",
        ]
        return "ConnectionProfile(\(fields.joined(separator: ", ")))"
    }

    public var domain: NSFileProviderDomain {
        let domain = NSFileProviderDomain(id: id, displayName: displayName)
        domain.supportsSyncingTrash = false
        return domain
    }

    // MARK: - Enable / Disable

    public func isEnabled() -> Bool {
        return enabled
    }

    public func setEnabled(_ enabled: Bool) {
        Task { await enabled ? enable() : disable() }
    }

    public func enable() async {
        do {
            save()
            await Connections.shared.endHostKeyCheck(id: id)
            let id = id
            try await DomainRegistry.shared.prepareOnDemand(domain: domain) {
                try await AppDB.shared.configurationForDemand(id: id)
            }
            self.enabled = true
            save()
            logger.notice("Profile enabled: \(self)")
        } catch {
            logger.error("Failed to enable \(self): \(error)")
        }
    }

    public func reconnectOnLaunch() async {
        await enable()
    }

    public func disable() async {
        await Connections.shared.endHostKeyCheck(id: id)
        await DomainRegistry.shared.disable(domain: domain)
        self.enabled = false
        save()
        logger.notice("Profile disabled: \(self)")
    }

    public func submitLiveSettings(settings: SettingsModel) {
        guard enabled else { return }
        let config: ConnectionConfig
        do {
            config = try ConnectionConfig(from: self, settings: settings)
        } catch {
            logger.notice("Live settings not applied to \(self): \(error)")
            return
        }
        Task { await DomainRegistry.shared.update(config: config) }
    }

    private func globalSettings() throws -> SettingsModel {
        guard let modelContext else { return SettingsModel() }
        return try modelContext.settings()
    }

    private func save() {
        do {
            try modelContext?.save()
        } catch {
            logger.error("Failed to save \(self): \(error)")
        }
    }

    public func pause() async {
        await DomainRegistry.shared.pause(domain: domain)
    }

    public func clearFailure() async {
        await Connections.shared.endHostKeyCheck(id: id)
        if enabled {
            await pause()
        } else {
            await DomainRegistry.shared.disable(domain: domain)
        }
    }

    public func poll() async {
        do {
            try await DomainRegistry.shared.poll(domain: domain)
        } catch {
            logger.error("Failed to poll \(self): \(error)")
        }
    }

    // MARK: - Password Management

    private var passwordKey: String {
        Keychain.shared.getPasswordKey(id: id)
    }

    public func getPassword() -> String? {
        Keychain.shared.get(passwordKey)
    }

    public func setPassword(_ password: String) {
        Keychain.shared.set(passwordKey, to: password)
    }

    public func deletePassword() {
        Keychain.shared.delete(passwordKey)
    }

    public func privateKeyUrl() throws -> URL {
        try resolveBookmark()
    }

    public func getPrivateKeyContents()
        throws(ConnectionConfig.ValidationError) -> String
    {
        guard
            let url = try? resolveBookmark(),
            url.startAccessingSecurityScopedResource()
        else {
            throw .privateKeyMissing
        }
        defer { url.stopAccessingSecurityScopedResource() }
        guard
            let base64PrivateKey = try? String(
                data: Data(contentsOf: url),
                encoding: .utf8
            )
        else {
            throw .privateKeyMissing
        }
        return base64PrivateKey
    }

    private func resolveBookmark() throws -> URL {
        guard let bookmark = bookmark else {
            throw ConnectionConfig.ValidationError.privateKeyMissing
        }
        var isStale = false
        let url = try URL(
            resolvingBookmarkData: bookmark,
            options: .withSecurityScope,
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )
        if isStale {
            guard url.startAccessingSecurityScopedResource() else {
                return url
            }
            defer { url.stopAccessingSecurityScopedResource() }
            self.bookmark = try url.bookmarkData(
                options: .withSecurityScope,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
        }
        return url
    }

    // MARK: - Host Key Management

    var effectiveHostKey: SSHHostKey? {
        trustedHostKey(for: socket)
    }

    public func trustHostKey(_ key: SSHHostKey) {
        trust(key, for: socket)
    }

    func resolveHostKey() async throws(ConnectionError) {
        do {
            _ = try await Connections.shared.checkHostKey(id: id) {
                [host, port = effectivePort]
                () async throws(ConnectionError) in
                let key = try await SSHClient.serverHostKey(host: host, port: port)
                throw .hostKeyNotTrusted(key)
            }
        } catch .cancelled {
            throw .cancelled
        } catch {
            eventLog.error(
                "Failed to connect to \(displayName)",
                detail: error.detail
            )
            throw error
        }
    }

    private func trust(_ key: SSHHostKey, for socket: String) {
        let replaced = trustedHostKey(for: socket)
        hostKey = "\(socket) \(key)"
        save()
        logger.notice("Trusted host key for \(socket): \(key.fingerprint)")
        var detail = "\(key.fingerprint) for \(socket)"
        if let replaced, replaced != key {
            detail += ", replacing \(replaced.fingerprint)"
        }
        eventLog.notice("Trusted host key for \(displayName)", detail: detail)
    }

    private func trustedHostKey(for socket: String) -> SSHHostKey? {
        guard let hostKey else { return nil }
        let fields = hostKey.split(separator: " ", maxSplits: 1)
        guard fields.count == 2, fields[0] == socket else { return nil }
        return SSHHostKey(String(fields[1]))
    }

    private var eventLog: Events<ContinuousClock>.Logger {
        Events.shared.logger(
            for: .connection,
            source: Event.Source(name: displayName, url: url)
        )
    }

    // MARK: - Ignore Files

    public var customizesIgnoreFiles: Bool {
        ignoreFilenames != nil
    }

    public func setCustomizesIgnoreFiles(
        _ customizes: Bool,
        settings: SettingsModel
    ) {
        ignoreFilenames =
            customizes ? effectiveIgnoreFilenames(settings: settings) : nil
    }

    public func validate(
        settings: SettingsModel
    ) throws(ConnectionConfig.ValidationError) {
        _ = try resolveConfigAuthMethod()
        try validateIgnoreFilenames(settings: settings)
    }

    fileprivate func validateIgnoreFilenames(
        settings: SettingsModel
    ) throws(ConnectionConfig.ValidationError) {
        try ConnectionConfig.validate(
            ignoreFilenames: effectiveIgnoreFilenames(settings: settings)
        )
    }

    // MARK: - Private Key Passphrase Management

    private var privateKeyPassphraseKey: String {
        Keychain.shared.getPrivateKeyPassphraseKey(id: id)
    }

    public func getPrivateKeyPassphrase() -> String? {
        Keychain.shared.get(privateKeyPassphraseKey)
    }

    public func setPrivateKeyPassphrase(_ passphrase: String) {
        Keychain.shared.set(privateKeyPassphraseKey, to: passphrase)
    }

    public func deletePrivateKeyPassphrase() {
        Keychain.shared.delete(privateKeyPassphraseKey)
    }

    fileprivate func resolveConfigAuthMethod()
        throws(ConnectionConfig.ValidationError) -> ConnectionConfig.AuthMethod
    {
        switch authMethod {
        case .password:
            guard let password = getPassword(), !password.isEmpty else {
                throw .passwordMissing
            }
            return .password(password)
        case .privateKey:
            let contents = try getPrivateKeyContents()
            let passphrase = getPrivateKeyPassphrase()
            do {
                _ = try SSHPrivateKey(
                    contents: contents,
                    passphrase: passphrase
                )
            } catch {
                guard case .privateKey(let failure, _)? = error as? SSHError
                else {
                    throw .privateKeyInvalid
                }
                throw ConnectionConfig.ValidationError(failure)
            }
            return .privateKey(
                contents: contents,
                passphrase: passphrase
            )
        case .none:
            return .none
        }
    }
}

extension ConnectionConfig.ValidationError {
    init(_ failure: SSHError.PrivateKeyFailure) {
        switch failure {
        case .unreadable:
            self = .privateKeyUnreadable
        case .passphraseRequired:
            self = .passphraseRequired
        case .invalid:
            self = .privateKeyInvalid
        }
    }
}

extension ModelContext {
    public func delete(
        connectionConfig config: ConnectionConfigModel
    ) async {
        await config.disable()
        config.deletePassword()
        config.deletePrivateKeyPassphrase()
        self.delete(config)
        logger.notice("Profile deleted: \(config)")
    }
}

extension ConnectionConfig {
    public init(
        from profile: ConnectionConfigModel,
        settings: SettingsModel
    ) throws(ValidationError) {
        try self.init(
            from: profile,
            settings: settings,
            authMethod: profile.resolveConfigAuthMethod()
        )
    }

    init(
        from profile: ConnectionConfigModel,
        settings: SettingsModel,
        authMethod: AuthMethod
    ) throws(ValidationError) {
        try profile.validateIgnoreFilenames(settings: settings)
        guard let hostKey = profile.effectiveHostKey else {
            throw .hostKeyUnknown
        }
        self.init(
            id: profile.id,
            name: profile.displayName,
            host: profile.host,
            port: profile.effectivePort,
            user: profile.effectiveUser(settings: settings),
            path: profile.effectivePath,
            authMethod: authMethod,
            ignoreFilenames: profile.effectiveIgnoreFilenames(settings: settings),
            hostKey: hostKey,
            poll: settings.effectivePoll,
            connectTimeout: settings.effectiveConnectTimeout,
            maxReconnectDelay: settings.effectiveMaxReconnectDelay
        )
    }
}
