import Foundation

public protocol TailscalePortProbing: Sendable {
    func isReachable(host: String, port: UInt16, timeout: Duration) async -> Bool
}

public struct TailscaleDiscovery: Sendable {
    private let reader: any TailscaleStatusReading
    private let prober: any TailscalePortProbing
    private let maxConcurrentProbes: Int
    private let probeTimeout: Duration

    public init(
        reader: any TailscaleStatusReading = TailscaleCLI(),
        prober: any TailscalePortProbing = TailscaleTCPProbe(),
        maxConcurrentProbes: Int = 8,
        probeTimeout: Duration = .seconds(2)
    ) {
        self.reader = reader
        self.prober = prober
        self.maxConcurrentProbes = max(1, maxConcurrentProbes)
        self.probeTimeout = probeTimeout
    }

    public func refresh(portOverrides: [String: UInt16] = [:], probePorts: Bool = true) async throws
        -> TailscaleSnapshot
    {
        var snapshot = try await TailscaleSnapshot.decode(reader.readStatus())
        try Task.checkCancellation()
        // Without Self.ID we cannot reliably exclude this Mac from a changed schema.
        guard snapshot.isRunning, snapshot.selfID != nil, probePorts else { return snapshot }
        let devices = snapshot.devices
        var candidates = devices.indices.filter { devices[$0].online && devices[$0].host != nil }
            .makeIterator()
        await withTaskGroup(of: (Int, Bool).self) { group in
            func enqueue(_ index: Int) {
                let device = devices[index]
                group.addTask {
                    guard !Task.isCancelled, let host = device.host else { return (index, false) }
                    let port = portOverrides[device.id] ?? 22
                    guard port > 0 else { return (index, false) }
                    return (
                        index,
                        await prober.isReachable(host: host, port: port, timeout: probeTimeout)
                    )
                }
            }
            for _ in 0..<maxConcurrentProbes {
                guard let index = candidates.next() else { break }
                enqueue(index)
            }
            for await (index, reachable) in group {
                snapshot.devices[index].sshReachable = reachable
                if !Task.isCancelled, let next = candidates.next() { enqueue(next) }
            }
        }
        try Task.checkCancellation()
        return snapshot
    }

    /// The caller owns the task. Cancelling it stops discovery; there is no
    /// detached polling or SSH reconnection loop. Failed refreshes preserve data.
    public func run(
        interval: Duration = .seconds(60),
        portOverrides: @Sendable () async -> [String: UInt16] = { [:] },
        onRefresh: @Sendable (Result<TailscaleSnapshot, any Error>) async -> Void
    ) async {
        guard interval > .zero else { return }
        while !Task.isCancelled {
            do {
                let result = try await refresh(portOverrides: portOverrides())
                try Task.checkCancellation()
                await onRefresh(.success(result))
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                await onRefresh(.failure(error))
            }
            do { try await Task.sleep(for: interval) } catch { return }
        }
    }
}
