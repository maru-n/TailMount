import Foundation
import Testing

@testable import TailMountDiscovery

func statusData(
    state: String = "Running",
    peers: String =
        #""p1":{"ID":"n1","HostName":"server","DNSName":"server.tail.test.","TailscaleIPs":["100.64.0.1"],"Online":true}"#
) -> Data {
    Data(
        """
        {"BackendState":"\(state)","Self":{"ID":"self","Online":true},"Peer":{\(peers)}}
        """.utf8)
}

struct FixedStatus: TailscaleStatusReading {
    var data = statusData()
    func readStatus() async throws -> Data { data }
}

actor RecordingProbe: TailscalePortProbing {
    private(set) var calls: [(String, UInt16)] = []
    private(set) var active = 0
    private(set) var peak = 0
    var reachable: Bool

    init(reachable: Bool = true) { self.reachable = reachable }

    func isReachable(host: String, port: UInt16, timeout: Duration) async -> Bool {
        calls.append((host, port))
        active += 1
        peak = max(peak, active)
        defer { active -= 1 }
        try? await Task.sleep(for: .milliseconds(10))
        return reachable
    }
}

struct TailscaleStatusTests {
    @Test func readsStableIdentityAndNormalizesDNS() throws {
        let snapshot = try TailscaleSnapshot.decode(statusData())
        let device = try #require(snapshot.devices.first)
        #expect(device.id == "n1")
        #expect(device.name == "server")
        #expect(device.host == "server.tail.test")
        #expect(device.addresses == ["100.64.0.1"])
        #expect(device.sshReachable == nil)
        #expect(snapshot.canReconcileRemovals)
    }

    @Test func ignoresUnknownFieldsAndExcludesSelfByStableID() throws {
        let snapshot = try TailscaleSnapshot.decode(
            statusData(
                peers:
                    #""different-map-key":{"ID":"self","Online":true},"p1":{"ID":"n1","Unknown":{"future":true},"DNSName":"","TailscaleIPs":["fd7a:115c:a1e0::1"]}"#
            ))
        #expect(snapshot.devices.count == 1)
        #expect(snapshot.devices.first?.host == "fd7a:115c:a1e0::1")
        #expect(snapshot.devices.first?.online == false)
    }

    @Test func malformedPeerDoesNotEraseGoodPeersOrAuthorizeRemoval() throws {
        let snapshot = try TailscaleSnapshot.decode(
            statusData(
                peers:
                    #""p1":{"ID":"n1","Online":true},"p2":{"ID":123},"p3":null,"p4":{"HostName":"missing-id"}"#
            ))
        #expect(snapshot.devices.map(\.id) == ["n1"])
        #expect(!snapshot.canReconcileRemovals)
    }

    @Test func duplicateIdentityMakesSnapshotIncomplete() throws {
        let snapshot = try TailscaleSnapshot.decode(
            statusData(peers: #""a":{"ID":"n1"},"b":{"ID":"n1"}"#))
        #expect(snapshot.devices.isEmpty)
        #expect(!snapshot.canReconcileRemovals)
    }

    @Test(arguments: ["Stopped", "NeedsLogin", "Starting", "FutureState"])
    func nonRunningStateCannotRemoveDevices(_ state: String) throws {
        let snapshot = try TailscaleSnapshot.decode(statusData(state: state))
        #expect(!snapshot.isRunning)
        #expect(!snapshot.canReconcileRemovals)
    }

    @Test(arguments: [
        #"{"BackendState":"Running","Self":{"ID":"self","Online":true}}"#,
        #"{"BackendState":"Running","Self":{"ID":"self","Online":true},"Peer":null}"#,
        #"{"BackendState":"Running","Self":{"ID":"self","Online":false},"Peer":{}}"#,
        #"{"BackendState":"Running","Peer":{}}"#,
    ])
    func partialSnapshotsCannotRemoveDevices(_ json: String) throws {
        #expect(try !TailscaleSnapshot.decode(Data(json.utf8)).canReconcileRemovals)
    }

    @Test func malformedTopLevelResponseFailsClosed() {
        #expect(throws: (any Error).self) {
            try TailscaleSnapshot.decode(Data(#"{"Peer":[]}"#.utf8))
        }
    }
}

struct TailscaleDiscoveryTests {
    @Test func probesOnlyOnlinePeersAndUsesPortOverride() async throws {
        let prober = RecordingProbe()
        let reader = FixedStatus(
            data: statusData(
                peers:
                    #""p1":{"ID":"n1","DNSName":"server.tail.test.","Online":true},"p2":{"ID":"n2","DNSName":"offline.tail.test.","Online":false},"p3":{"ID":"n3","Online":true}"#
            ))
        let snapshot = try await TailscaleDiscovery(reader: reader, prober: prober)
            .refresh(portOverrides: ["n1": 2222])
        #expect(await prober.calls.count == 1)
        #expect(await prober.calls.first?.1 == 2222)
        #expect(snapshot.devices.first?.sshReachable == true)
        #expect(snapshot.devices.last?.sshReachable == nil)
    }

    @Test func boundsProbeConcurrency() async throws {
        let peers = (0..<25).map {
            #""p\#($0)":{"ID":"n\#($0)","DNSName":"server\#($0).test.","Online":true}"#
        }.joined(separator: ",")
        let prober = RecordingProbe()
        let discovery = TailscaleDiscovery(
            reader: FixedStatus(data: statusData(peers: peers)), prober: prober,
            maxConcurrentProbes: 3
        )
        let result = try await discovery.refresh()
        #expect(result.devices.count == 25)
        #expect(await prober.calls.count == 25)
        #expect(await prober.peak <= 3)
        #expect(await prober.peak > 1)
    }

    @Test func noProbesWhenDisconnectedOrExplicitlyDisabled() async throws {
        let prober = RecordingProbe()
        _ = try await TailscaleDiscovery(
            reader: FixedStatus(data: statusData(state: "Stopped")), prober: prober
        ).refresh()
        _ = try await TailscaleDiscovery(reader: FixedStatus(), prober: prober).refresh(
            probePorts: false)
        let unknownSelf = FixedStatus(
            data: Data(
                #"{"BackendState":"Running","Peer":{"p":{"ID":"n1","DNSName":"server.test","Online":true}}}"#
                    .utf8))
        _ = try await TailscaleDiscovery(reader: unknownSelf, prober: prober).refresh()
        #expect(await prober.calls.isEmpty)
    }

    @Test func immediateCancellationDoesNotProbe() async throws {
        let prober = RecordingProbe()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await TailscaleDiscovery(reader: FixedStatus(), prober: prober).refresh()
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await prober.calls.isEmpty)
    }

    @Test func periodicDiscoveryRunsImmediatelyAndStopsOnCancellation() async throws {
        let counter = RefreshCounter()
        let discovery = TailscaleDiscovery(reader: FixedStatus(), prober: RecordingProbe())
        let task = Task {
            await discovery.run(interval: .milliseconds(10)) { _ in await counter.increment() }
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while await counter.value < 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        task.cancel()
        await task.value
        let count = await counter.value
        #expect(count >= 2)
        try await Task.sleep(for: .milliseconds(30))
        #expect(await counter.value == count)
    }

    @Test func tcpProbeRejectsInvalidPortAndExpiredDeadline() async {
        let probe = TailscaleTCPProbe()
        #expect(await !probe.isReachable(host: "127.0.0.1", port: 0, timeout: .seconds(1)))
        #expect(await !probe.isReachable(host: "127.0.0.1", port: 22, timeout: .zero))
    }
}

private actor RefreshCounter {
    var value = 0
    func increment() { value += 1 }
}
