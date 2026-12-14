import Common
import FileProvider
import SwiftRussh

public struct ConnectionConfig: Message, CustomStringConvertible {
    public enum ValidationError: Error, Equatable {
        case passwordMissing
        case privateKeyMissing
        case privateKeyUnreadable
        case passphraseRequired
        case privateKeyInvalid
        case ignoreFilenameInvalid
        case hostKeyUnknown
    }

    public enum AuthMethod: Message, CustomStringConvertible {
        case none
        case password(String)
        case privateKey(contents: String, passphrase: String?)

        public var description: String {
            switch self {
            case .none:
                return ".none"
            case .password:
                return ".password"
            case .privateKey:
                return ".privateKey"
            }
        }
    }

    public let id: UUID
    public let name: String
    public let host: String
    public let port: UInt16
    public let user: String
    public let path: String
    public let authMethod: AuthMethod
    public let ignoreFilenames: [String]
    public let hostKey: SSHHostKey
    public let poll: PollSettings?
    public let connectTimeout: Duration
    public let maxReconnectDelay: Duration
    public var onDemand: Bool = false

    public init(
        id: UUID,
        name: String,
        host: String,
        port: UInt16,
        user: String,
        path: String,
        authMethod: AuthMethod,
        ignoreFilenames: [String],
        hostKey: SSHHostKey,
        poll: PollSettings?,
        connectTimeout: Duration,
        maxReconnectDelay: Duration,
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.user = user
        self.path = path.hasSuffix("/") ? String(path.dropLast()) : path
        self.authMethod = authMethod
        var seen = Set<String>()
        self.ignoreFilenames = ignoreFilenames.filter {
            seen.insert($0).inserted
        }
        self.hostKey = hostKey
        self.poll = poll
        self.connectTimeout = connectTimeout
        self.maxReconnectDelay = maxReconnectDelay
    }

    public var socket: String {
        var result = "\(host)"
        if port != 22 {
            result += ":\(port)"
        }
        return result
    }

    public var url: String {
        var result = "\(user)@\(socket)"
        if !path.isEmpty {
            result += ":\(path)"
        }
        return result
    }

    public var description: String {
        "ConnectionConfig(id: \(id), name: \(name), url: \(url), authMethod: \(authMethod))"
    }

    public var detailedDescription: String {
        let fields = [
            "id: \(id)",
            "name: \(name)",
            "url: \(url)",
            "authMethod: \(authMethod)",
            "ignoreFilenames: \(ignoreFilenames)",
            "poll: \(poll.map(String.init(describing:)) ?? "manual")",
            "connectTimeout: \(connectTimeout)",
            "maxReconnectDelay: \(maxReconnectDelay)",
        ]
        return "ConnectionConfig(\(fields.joined(separator: ", ")))"
    }

    public var domain: NSFileProviderDomain {
        let domain = NSFileProviderDomain(id: id, displayName: name)
        if onDemand { domain.supportsSyncingTrash = false }
        return domain
    }

    public static func validate(
        ignoreFilenames: [String]
    ) throws(ValidationError) {
        let invalid = ignoreFilenames.contains {
            $0.isEmpty || $0 == "." || $0 == ".." || $0.contains("/")
        }
        if invalid {
            throw .ignoreFilenameInvalid
        }
    }

    public func path(for subpath: String = "") -> String {
        let parts = [path, subpath].filter { !$0.isEmpty }
        return parts.isEmpty ? "." : parts.joined(separator: "/")
    }
}
