import CoreKit

extension ConnectionError {
    var systemImage: String {
        switch self {
        case .invalidPrivateKey, .authenticationFailed:
            "lock.circle"
        case .hostKeyChanged, .hostKeyNotTrusted:
            "exclamationmark.shield"
        case .unknownHost, .connectionRefused, .connectionTimedOut,
            .hostUnreachable, .connectionLost:
            "network.slash"
        case .remotePathNotFound, .remotePathNotDirectory:
            "questionmark.folder"
        case .cancelled, .unknown:
            "bolt.slash"
        }
    }
}
