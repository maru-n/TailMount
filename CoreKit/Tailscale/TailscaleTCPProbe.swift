import Foundation
import Network

public struct TailscaleTCPProbe: TailscalePortProbing {
    public init() {}

    public func isReachable(host: String, port: UInt16, timeout: Duration) async -> Bool {
        guard port > 0, let port = NWEndpoint.Port(rawValue: port), timeout > .zero else {
            return false
        }
        let attempt = ProbeAttempt(host: host, port: port, timeout: timeout)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { attempt.start($0) }
        } onCancel: {
            attempt.cancel()
        }
    }
}

/// All mutable state and callbacks are confined to queue, including cancellation
/// before start. No bytes are sent, and SSH authentication is never attempted.
private final class ProbeAttempt: @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.tailmount.tcp-probe")
    private let connection: NWConnection
    private let timeout: Duration
    private var continuation: CheckedContinuation<Bool, Never>?
    private var completed = false
    private var cancelled = false

    init(host: String, port: NWEndpoint.Port, timeout: Duration) {
        connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
        self.timeout = timeout
    }

    func start(_ continuation: CheckedContinuation<Bool, Never>) {
        queue.async {
            self.continuation = continuation
            guard !self.cancelled else {
                self.finish(false)
                return
            }
            self.connection.stateUpdateHandler = { state in
                switch state {
                case .ready: self.finish(true)
                case .failed, .cancelled: self.finish(false)
                default: break
                }
            }
            let components = self.timeout.components
            let seconds = Double(components.seconds) + Double(components.attoseconds) / 1e18
            self.queue.asyncAfter(deadline: .now() + seconds) { [weak self] in self?.finish(false) }
            self.connection.start(queue: self.queue)
        }
    }

    func cancel() {
        queue.async {
            self.cancelled = true
            if self.continuation != nil { self.finish(false) }
        }
    }

    private func finish(_ result: Bool) {
        guard !completed else { return }
        completed = true
        connection.stateUpdateHandler = nil
        connection.cancel()
        continuation?.resume(returning: result)
        continuation = nil
    }
}
