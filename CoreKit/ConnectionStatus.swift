import Common
import Foundation
import SwiftRussh

public enum OfflineReason: Equatable, Sendable {
    case disconnected
    case disabled
    case paused
    case failed(ConnectionError)
    case xpcUnreachable(otherExtension: URL?)

    public var text: String {
        switch self {
        case .disconnected:
            "Open this device in Finder to connect."
        case .disabled:
            "The connection is disconnecting."
        case .paused:
            "The connection is paused. Resume it from the SSHadow menu."
        case .failed(.hostKeyNotTrusted):
            "Confirm this device's SSH host key in TailMount before connecting."
        case .failed(.hostKeyChanged):
            "The server's host key changed. Open TailMount to review it."
        case .failed:
            "The server is unreachable. Check your network connection."
        case .xpcUnreachable:
            "SSHadow can't connect to its extension. Open SSHadow for help."
        }
    }
}

public enum ConnectionStatus: Equatable, Sendable {
    case offline(OfflineReason)
    case disconnecting(OfflineReason)
    case connecting
    case reconnecting(ConnectionError?, nextAttempt: Date?)
    case online
}
