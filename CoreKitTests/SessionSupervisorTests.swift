import Common
import FileProvider
import Foundation
import SwiftData
import TestKit
import Testing

@testable import CoreKit

private actor SpyXPCBroker: XPCBroker {
    enum Call: Equatable {
        case broker
        case ready
        case teardown
    }

    private(set) var calls: [Call] = []
    private(set) var cancelledTeardowns = 0
    private(set) var onUnreachable: UnreachableHandler?
    private var unreachable: URL??
    private var isConnected = false

    func failNextBroker(otherExtension: URL?) {
        unreachable = otherExtension
    }

    func broker(
        exporting service: any CoreXPC & Sendable,
        onUnreachable: @escaping UnreachableHandler
    ) async {
        calls.append(.broker)
        self.onUnreachable = onUnreachable
        if let unreachable {
            self.unreachable = nil
            onUnreachable(unreachable)
        } else {
            isConnected = true
        }
    }

    func ready() async -> Bool {
        guard isConnected else { return false }
        calls.append(.ready)
        return true
    }

    func teardown() async {
        isConnected = false
        calls.append(.teardown)
        if Task.isCancelled { cancelledTeardowns += 1 }
    }
}

private actor SpyExtensionController: ExtensionController {
    enum Call: Equatable {
        case resume
        case suspend
        case remove
        case retryUnreachable
    }

    private(set) var calls: [Call] = []
    private var holdsSuspends = false
    private var suspendGate: CheckedContinuation<Void, Never>?
    private var suspendingWaiter: CheckedContinuation<Void, Never>?

    /// Make later suspends block until `releaseSuspend()`, as File Provider
    /// can for a domain it failed to start.
    func holdSuspends() {
        holdsSuspends = true
    }

    func waitUntilSuspending() async {
        guard suspendGate == nil else { return }
        await withCheckedContinuation { suspendingWaiter = $0 }
    }

    func releaseSuspend() {
        holdsSuspends = false
        suspendGate?.resume()
        suspendGate = nil
    }

    func resume() async {
        calls.append(.resume)
    }

    func suspend(
        reason: String,
        options: NSFileProviderManager.DisconnectionOptions
    ) async {
        calls.append(.suspend)
        guard holdsSuspends else { return }
        await withCheckedContinuation { gate in
            suspendGate = gate
            suspendingWaiter?.resume()
            suspendingWaiter = nil
        }
    }

    func remove() async {
        calls.append(.remove)
    }

    func retryUnreachable() async {
        calls.append(.retryUnreachable)
    }
}

private actor SpySessionProvider {
    private let base: Session.Provider
    private let gateFromCall: Int?
    private var failuresRemaining: Int
    private var failureError: ConnectionError = .connectionRefused
    private var isGated = false
    private var gate: CheckedContinuation<Void, Never>?
    private var gatedWaiter: CheckedContinuation<Void, Never>?

    private(set) var callCount = 0
    private(set) var capturedHandler: Session.ConnectionLostHandler?
    private(set) var capturedConfig: ConnectionConfig?

    init(
        base: @escaping Session.Provider,
        failuresBeforeSuccess: Int = 0,
        gateFromCall: Int? = nil
    ) {
        self.base = base
        self.failuresRemaining = failuresBeforeSuccess
        self.gateFromCall = gateFromCall
    }

    /// Arm the provider to fail its next `count` connects with `error` before
    /// succeeding.
    func failNextConnects(
        _ count: Int,
        with error: ConnectionError = .connectionRefused
    ) {
        failuresRemaining = count
        failureError = error
    }

    /// Suspend until a connect blocks on the gate.
    func waitUntilGated() async {
        guard !isGated else { return }
        await withCheckedContinuation { gatedWaiter = $0 }
    }

    /// Unblock a pending gated connect so its `open()` can finish.
    func release() {
        gate?.resume()
        gate = nil
    }

    nonisolated func provider() -> Session.Provider {
        { config, handler in
            try await self.connect(config, handler)
        }
    }

    private func connect(
        _ config: ConnectionConfig,
        _ handler: @escaping Session.ConnectionLostHandler
    ) async throws(ConnectionError) -> Session {
        callCount += 1
        capturedHandler = handler
        capturedConfig = config
        let fails = failuresRemaining > 0
        let session = fails ? nil : try await base(config, handler)
        if let gateFromCall, callCount >= gateFromCall {
            isGated = true
            gatedWaiter?.resume()
            gatedWaiter = nil
            await withCheckedContinuation { gate = $0 }
            isGated = false
        }
        guard let session else {
            failuresRemaining -= 1
            throw failureError
        }
        return session
    }
}

private final class StatusSpy: @unchecked Sendable {
    private let lock = NSLock()
    private var _statuses: [ConnectionStatus] = []

    var statuses: [ConnectionStatus] {
        lock.withLock { _statuses }
    }

    func handler() -> SessionSupervisor.StatusChangeHandler {
        { status in
            self.lock.withLock { self._statuses.append(status) }
        }
    }
}

private func waitUntilOnline(
    _ supervisor: SessionSupervisor,
    timeout: Duration = .seconds(30),
    sourceLocation: SourceLocation = #_sourceLocation
) async throws {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await supervisor.status == .online {
            return
        }
        try await Task.sleep(for: .milliseconds(5))
    }
    Issue.record(
        "Supervisor did not come online within \(timeout)",
        sourceLocation: sourceLocation
    )
}

private let otherExtension = URL(
    filePath: "/Volumes/SSHadow/TailMount.app/Contents/PlugIns/Extension.appex"
)

private func waitUntil(
    _ supervisor: SessionSupervisor,
    is status: ConnectionStatus,
    timeout: Duration = .seconds(5),
    sourceLocation: SourceLocation = #_sourceLocation
) async throws {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await supervisor.status == status {
            return
        }
        try await Task.sleep(for: .milliseconds(5))
    }
    Issue.record(
        "Supervisor did not reach \(status) within \(timeout)",
        sourceLocation: sourceLocation
    )
}

struct SessionSupervisorTests {
    @Test func onDemandBrokersWithoutSSHAndSharesConcurrentRequests() async throws {
        let sandbox = TestSandbox()
        let config = try sandbox.config
        let xpc = SpyXPCBroker()
        let ext = SpyExtensionController()
        let provider = try await SpySessionProvider(base: sandbox.sessionProvider(), gateFromCall: 1)
        let supervisor = SessionSupervisor(
            domain: sandbox.domain, idleTimeout: .milliseconds(40),
            openSession: provider.provider(), xpc: xpc, ext: ext, onStatusChange: { _ in }
        )
        await supervisor.prepareOnDemand { config }
        #expect(await provider.callCount == 0)
        #expect(await supervisor.status == .offline(.disconnected))
        await #expect(throws: CoreError.serverUnreachable) {
            try await supervisor.withSession(connectIfNeeded: false) { _ in }
        }
        #expect(await provider.callCount == 0)

        let first = Task { try await supervisor.withSession { _ in 1 } }
        await provider.waitUntilGated()
        let second = Task { try await supervisor.withSession { _ in 2 } }
        await provider.release()
        #expect(try await first.value == 1)
        #expect(try await second.value == 2)
        #expect(await provider.callCount == 1)
        try await waitUntil(supervisor, is: .offline(.disconnected))
        #expect(await xpc.calls.filter { $0 == .teardown }.isEmpty)
        #expect(await ext.calls.filter { $0 == .suspend || $0 == .remove }.isEmpty)

        let next = Task { try await supervisor.withSession { _ in 3 } }
        await provider.waitUntilGated()
        await provider.release()
        #expect(try await next.value == 3)
        #expect(await provider.callCount == 2)
        await supervisor.disable()
    }

    @Test func onDemandKeepsAnActiveOperationAndDoesNotRetryUnusedFailures() async throws {
        let sandbox = TestSandbox()
        let config = try sandbox.config
        let provider = try await SpySessionProvider(base: sandbox.sessionProvider())
        let supervisor = SessionSupervisor(
            domain: sandbox.domain, idleTimeout: .milliseconds(40),
            openSession: provider.provider(), xpc: SpyXPCBroker(),
            ext: SpyExtensionController(), onStatusChange: { _ in }
        )
        await supervisor.prepareOnDemand { config }
        let operation = Task {
            try await supervisor.withSession { _ in
                try await Task.sleep(for: .milliseconds(200))
            }
        }
        try await waitUntilOnline(supervisor)
        try await Task.sleep(for: .milliseconds(80))
        #expect(await supervisor.status == .online)
        try await operation.value
        try await waitUntil(supervisor, is: .offline(.disconnected))

        await provider.failNextConnects(1, with: .connectionRefused)
        await #expect(throws: ConnectionError.connectionRefused) {
            try await supervisor.withSession { _ in }
        }
        await #expect(throws: CoreError.serverUnreachable) {
            try await supervisor.withSession { _ in }
        }
        try await Task.sleep(for: .milliseconds(80))
        #expect(await provider.callCount == 2)
        await supervisor.disable()
    }

    @Test func withSessionThrowsWhenOffline() async throws {
        let sandbox = TestSandbox()
        let supervisor = try await SessionSupervisor(
            domain: sandbox.domain,
            openSession: sandbox.sessionProvider(),
            xpc: SpyXPCBroker(),
            ext: SpyExtensionController(),
            onStatusChange: { _ in }
        )

        await #expect(throws: CoreError.serverUnreachable) {
            try await supervisor.withSession { _ in }
        }
    }

    @Test func connectResumesBrokersAndServesSession() async throws {
        let sandbox = TestSandbox()
        let xpc = SpyXPCBroker()
        let ext = SpyExtensionController()
        let provider = try await SpySessionProvider(
            base: sandbox.sessionProvider()
        )
        let supervisor = SessionSupervisor(
            domain: sandbox.domain,
            openSession: provider.provider(),
            xpc: xpc,
            ext: ext,
            onStatusChange: { _ in }
        )

        try await supervisor.connect(config: try sandbox.config)

        #expect(await provider.callCount == 1)
        // Items that failed while the domain was disconnected wait out File
        // Provider's backoff, several seconds, before it retries them. Once
        // the extension is ready, signalling that the server is reachable
        // makes it retry them straight away.
        #expect(await ext.calls == [.resume, .retryUnreachable])
        #expect(await xpc.calls == [.broker, .ready])
        #expect(await supervisor.status == .online)

        await supervisor.disable()
    }

    @Test func connectThrowsAndStaysOfflineWhenConnectFails() async throws {
        let sandbox = TestSandbox()
        let xpc = SpyXPCBroker()
        let ext = SpyExtensionController()
        let provider = try await SpySessionProvider(
            base: sandbox.sessionProvider(),
            failuresBeforeSuccess: 1
        )
        let supervisor = SessionSupervisor(
            domain: sandbox.domain,
            openSession: provider.provider(),
            xpc: xpc,
            ext: ext,
            onStatusChange: { _ in }
        )

        // connect() surfaces the failure rather than retrying.
        await #expect(throws: ConnectionError.connectionRefused) {
            try await supervisor.connect(config: try sandbox.config)
        }
        #expect(await provider.callCount == 1)
        #expect(await ext.calls.isEmpty)
        #expect(await xpc.calls.isEmpty)
        #expect(
            await supervisor.status == .offline(.failed(.connectionRefused))
        )
    }

    @Test func reconnectRetriesUntilConnectSucceeds() async throws {
        let sandbox = TestSandbox()
        sandbox.maxReconnectDelay = .milliseconds(5)
        let provider = try await SpySessionProvider(
            base: sandbox.sessionProvider()
        )
        let supervisor = SessionSupervisor(
            domain: sandbox.domain,
            initialBackoff: .milliseconds(1),
            openSession: provider.provider(),
            xpc: SpyXPCBroker(),
            ext: SpyExtensionController(),
            onStatusChange: { _ in }
        )

        // First connect succeeds, then arm two failures for the reconnects
        // that follow a lost connection.
        try await supervisor.connect(config: try sandbox.config)
        #expect(await provider.callCount == 1)
        await provider.failNextConnects(2)

        // Losing the connection triggers a reconnect that retries through the
        // two failures before the third attempt succeeds.
        let handler = try #require(await provider.capturedHandler)
        await handler(ConnectionError.connectionRefused)

        try await waitUntilOnline(supervisor)
        #expect(await provider.callCount == 4)

        await supervisor.disable()
    }

    @Test func connectionLostSuspendsThenReconnects() async throws {
        let sandbox = TestSandbox()
        sandbox.maxReconnectDelay = .milliseconds(5)
        let xpc = SpyXPCBroker()
        let ext = SpyExtensionController()
        let provider = try await SpySessionProvider(
            base: sandbox.sessionProvider()
        )
        let supervisor = SessionSupervisor(
            domain: sandbox.domain,
            initialBackoff: .milliseconds(1),
            openSession: provider.provider(),
            xpc: xpc,
            ext: ext,
            onStatusChange: { _ in }
        )

        try await supervisor.connect(config: try sandbox.config)
        #expect(await provider.callCount == 1)

        // Simulate the session reporting a lost connection.
        let handler = try #require(await provider.capturedHandler)
        await handler(ConnectionError.connectionRefused)

        #expect(await ext.calls.contains(.suspend))
        #expect(await xpc.calls.contains(.teardown))

        try await waitUntilOnline(supervisor)
        #expect(await provider.callCount == 2)

        await supervisor.disable()
    }

    @Test func connectionLostReportedFromCancelledTaskTearsDownCleanly()
        async throws
    {
        let sandbox = TestSandbox()
        sandbox.maxReconnectDelay = .milliseconds(5)
        let xpc = SpyXPCBroker()
        let provider = try await SpySessionProvider(
            base: sandbox.sessionProvider()
        )
        let supervisor = SessionSupervisor(
            domain: sandbox.domain,
            initialBackoff: .milliseconds(1),
            openSession: provider.provider(),
            xpc: xpc,
            ext: SpyExtensionController(),
            onStatusChange: { _ in }
        )

        try await supervisor.connect(config: try sandbox.config)
        let handler = try #require(await provider.capturedHandler)

        await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await handler(ConnectionError.connectionRefused)
        }.value

        #expect(await xpc.calls.contains(.teardown))
        #expect(await xpc.cancelledTeardowns == 0)

        try await waitUntilOnline(supervisor)
        await supervisor.disable()
    }

    @Test func connectionLostAfterPauseDoesNotReconnect() async throws {
        let sandbox = TestSandbox()
        sandbox.maxReconnectDelay = .milliseconds(5)
        let spy = StatusSpy()
        let provider = try await SpySessionProvider(
            base: sandbox.sessionProvider()
        )
        let supervisor = SessionSupervisor(
            domain: sandbox.domain,
            initialBackoff: .milliseconds(1),
            openSession: provider.provider(),
            xpc: SpyXPCBroker(),
            ext: SpyExtensionController(),
            onStatusChange: spy.handler()
        )

        try await supervisor.connect(config: try sandbox.config)
        #expect(await provider.callCount == 1)

        // Capture the connection-lost handler before pausing, then pause the
        // connection (as a user would while a download is in flight).
        let handler = try #require(await provider.capturedHandler)
        await supervisor.pause()

        // A lost connection now reports in, but because the connection was
        // toggled offline it must not trigger a reconnect.
        await handler(ConnectionError.connectionRefused)

        // Give any errant reconnect a chance to fire, then confirm none did.
        try await Task.sleep(for: .milliseconds(20))
        #expect(await provider.callCount == 1)
        #expect(spy.statuses.last == .offline(.paused))
    }

    @Test func connectionLostWhileConnectingDoesNotReconnect() async throws {
        let sandbox = TestSandbox()
        sandbox.maxReconnectDelay = .milliseconds(5)
        let spy = StatusSpy()
        let provider = try await SpySessionProvider(
            base: sandbox.sessionProvider(),
            gateFromCall: 1
        )
        let supervisor = SessionSupervisor(
            domain: sandbox.domain,
            initialBackoff: .milliseconds(1),
            openSession: provider.provider(),
            xpc: SpyXPCBroker(),
            ext: SpyExtensionController(),
            onStatusChange: spy.handler()
        )

        // Kick off a connect that blocks inside open(), leaving the supervisor
        // parked in the .connecting state.
        let connectTask = Task {
            try await supervisor.connect(config: try sandbox.config)
        }
        await provider.waitUntilGated()

        // A stale connection-lost handler fires mid-connect. Since we aren't
        // online, it must be ignored rather than starting a competing
        // reconnect that races the in-flight open().
        let handler = try #require(await provider.capturedHandler)
        await handler(ConnectionError.connectionRefused)

        // Release the gate; the connect path still owns the outcome and comes
        // online, with no teardown/reconnect from the stale handler.
        await provider.release()
        try await connectTask.value

        #expect(spy.statuses == [.connecting, .online])
        #expect(await supervisor.status == .online)

        await supervisor.disable()
    }

    @Test func disableWhileConnectingCancelsAndRemoves() async throws {
        let sandbox = TestSandbox()
        let spy = StatusSpy()
        let xpc = SpyXPCBroker()
        let ext = SpyExtensionController()
        let provider = try await SpySessionProvider(
            base: sandbox.sessionProvider(),
            gateFromCall: 1
        )
        let supervisor = SessionSupervisor(
            domain: sandbox.domain,
            openSession: provider.provider(),
            xpc: xpc,
            ext: ext,
            onStatusChange: spy.handler()
        )

        // Park the connect inside its openSession call, then disable, and
        // release the gate once disable() has taken over.
        let connectTask = Task {
            try await supervisor.connect(config: try sandbox.config)
        }
        await provider.waitUntilGated()
        let disableTask = Task { await supervisor.disable() }
        while spy.statuses.contains(.disconnecting(.disabled)) == false {
            try await Task.sleep(for: .milliseconds(1))
        }
        await provider.release()
        await disableTask.value

        // The connect reports that it was cancelled rather than succeeding,
        // its session is torn down, and the domain is removed.
        await #expect(throws: ConnectionError.cancelled) {
            try await connectTask.value
        }
        #expect(await xpc.calls == [.broker, .teardown])
        #expect(await xpc.cancelledTeardowns == 0)
        #expect(await ext.calls == [.resume, .suspend, .remove])
        #expect(
            spy.statuses == [
                .connecting, .disconnecting(.disabled), .offline(.disabled),
            ]
        )
    }

    @Test func pauseWhileConnectingSuspendsInsteadOfComingOnline()
        async throws
    {
        let sandbox = TestSandbox()
        let spy = StatusSpy()
        let xpc = SpyXPCBroker()
        let ext = SpyExtensionController()
        let provider = try await SpySessionProvider(
            base: sandbox.sessionProvider(),
            gateFromCall: 1
        )
        let supervisor = SessionSupervisor(
            domain: sandbox.domain,
            openSession: provider.provider(),
            xpc: xpc,
            ext: ext,
            onStatusChange: spy.handler()
        )

        let connectTask = Task {
            try await supervisor.connect(config: try sandbox.config)
        }
        await provider.waitUntilGated()
        let pauseTask = Task { await supervisor.pause() }
        while spy.statuses.contains(.disconnecting(.paused)) == false {
            try await Task.sleep(for: .milliseconds(1))
        }
        await provider.release()
        await pauseTask.value

        await #expect(throws: ConnectionError.cancelled) {
            try await connectTask.value
        }
        #expect(await xpc.calls == [.broker, .teardown])
        #expect(await xpc.cancelledTeardowns == 0)
        #expect(await ext.calls == [.resume, .suspend])
        #expect(
            spy.statuses == [
                .connecting, .disconnecting(.paused), .offline(.paused),
            ]
        )
    }

    @Test func disableWhileConnectFailsReportsCancelled() async throws {
        let sandbox = TestSandbox()
        let spy = StatusSpy()
        let xpc = SpyXPCBroker()
        let ext = SpyExtensionController()
        let provider = try await SpySessionProvider(
            base: sandbox.sessionProvider(),
            failuresBeforeSuccess: 1,
            gateFromCall: 1
        )
        let supervisor = SessionSupervisor(
            domain: sandbox.domain,
            openSession: provider.provider(),
            xpc: xpc,
            ext: ext,
            onStatusChange: spy.handler()
        )

        let connectTask = Task {
            try await supervisor.connect(config: try sandbox.config)
        }
        await provider.waitUntilGated()
        let disableTask = Task { await supervisor.disable() }
        while spy.statuses.contains(.disconnecting(.disabled)) == false {
            try await Task.sleep(for: .milliseconds(1))
        }
        await provider.release()
        await disableTask.value

        // The failed connect doesn't overwrite the disabled state with its own
        // error, and the domain is still removed.
        await #expect(throws: ConnectionError.cancelled) {
            try await connectTask.value
        }
        #expect(await xpc.calls == [])
        #expect(await ext.calls == [.remove])
        #expect(
            spy.statuses == [
                .connecting, .disconnecting(.disabled), .offline(.disabled),
            ]
        )
    }

    @Test func disableRemoves() async throws {
        let sandbox = TestSandbox()
        let xpc = SpyXPCBroker()
        let ext = SpyExtensionController()
        let provider = try await SpySessionProvider(
            base: sandbox.sessionProvider()
        )
        let supervisor = SessionSupervisor(
            domain: sandbox.domain,
            openSession: provider.provider(),
            xpc: xpc,
            ext: ext,
            onStatusChange: { _ in }
        )

        try await supervisor.connect(config: try sandbox.config)
        await supervisor.disable()

        #expect(await ext.calls.last == .remove)
        #expect(await xpc.calls.last == .teardown)
        #expect(await supervisor.status == .offline(.disabled))
    }

    @Test func pauseSuspendsAndClosesRatherThanRemoves() async throws {
        let sandbox = TestSandbox()
        let xpc = SpyXPCBroker()
        let ext = SpyExtensionController()
        let provider = try await SpySessionProvider(
            base: sandbox.sessionProvider()
        )
        let supervisor = SessionSupervisor(
            domain: sandbox.domain,
            openSession: provider.provider(),
            xpc: xpc,
            ext: ext,
            onStatusChange: { _ in }
        )

        try await supervisor.connect(config: try sandbox.config)
        await supervisor.pause()

        // pause() suspends the domain (preserving the cache); it must not
        // remove it the way disable() does.
        #expect(await ext.calls == [.resume, .retryUnreachable, .suspend])
        #expect(await xpc.calls == [.broker, .ready, .teardown])
        #expect(await xpc.cancelledTeardowns == 0)
        #expect(await supervisor.status == .offline(.paused))
    }

    @Test func pauseWhileReconnectInFlightTearsDownInsteadOfComingOnline()
        async throws
    {
        let sandbox = TestSandbox()
        sandbox.maxReconnectDelay = .milliseconds(5)
        let spy = StatusSpy()
        let xpc = SpyXPCBroker()
        let ext = SpyExtensionController()
        let provider = try await SpySessionProvider(
            base: sandbox.sessionProvider(),
            gateFromCall: 2
        )
        let supervisor = SessionSupervisor(
            domain: sandbox.domain,
            initialBackoff: .milliseconds(1),
            openSession: provider.provider(),
            xpc: xpc,
            ext: ext,
            onStatusChange: spy.handler()
        )

        // Come online, then lose the connection to enter the reconnect loop.
        try await supervisor.connect(config: try sandbox.config)
        let handler = try #require(await provider.capturedHandler)
        await handler(ConnectionError.connectionRefused)

        // Park the reconnect inside its openSession call so we can pause while
        // the reconnect's open() is in flight.
        await provider.waitUntilGated()

        // Pause. cancel() marks us .disconnecting and then blocks awaiting the
        // (uncancellable) reconnect task, so run pause concurrently and release
        // the gate only once the .disconnecting transition is observable.
        let pauseTask = Task { await supervisor.pause() }
        while spy.statuses.contains(.disconnecting(.paused)) == false {
            try await Task.sleep(for: .milliseconds(1))
        }
        await provider.release()
        await pauseTask.value

        // The freshly-opened reconnect session must be torn down rather than
        // left online: broker/teardown and resume/suspend stay balanced, so the
        // domain is suspended exactly once per teardown (no leak, no double
        // suspend), and we never came online on the reconnect.
        #expect(
            await xpc.calls == [.broker, .ready, .teardown, .broker, .teardown]
        )
        #expect(await ext.calls == [.resume, .retryUnreachable, .suspend, .resume, .suspend])
        #expect(await provider.callCount == 2)
        #expect(spy.statuses.last == .offline(.paused))
    }

    @Test func pauseStopsAReconnectTheServerNeverAnswers() async throws {
        let silent = try SilentListener()
        defer { silent.close() }
        let sandbox = TestSandbox()
        let supervisor = try await SessionSupervisor(
            domain: sandbox.domain,
            openSession: sandbox.sessionProvider(),
            xpc: SpyXPCBroker(),
            ext: SpyExtensionController(),
            events: sandbox.events,
            onStatusChange: { _ in }
        )
        let config = ConnectionConfig(
            id: sandbox.id,
            name: sandbox.name,
            host: "127.0.0.1",
            port: silent.port,
            user: sandbox.user,
            path: "",
            authMethod: .none,
            ignoreFilenames: [],
            hostKey: unrelatedHostKey,
            poll: nil,
            connectTimeout: .seconds(60),
            maxReconnectDelay: .seconds(60)
        )
        await supervisor.reconnect(config: config)
        try await Task.sleep(for: .milliseconds(200))

        let start = ContinuousClock.now
        await supervisor.pause()

        #expect(ContinuousClock.now - start < .seconds(5))
        #expect(await supervisor.status == .offline(.paused))
        await expect(eventually: { @MainActor in
            sandbox.eventStore.savedEvents.contains {
                $0.message.hasPrefix("Paused connection")
            }
        })
        #expect(
            await !sandbox.eventStore.savedEvents.contains {
                $0.message.hasPrefix("Reconnecting")
            }
        )
    }

    @Test func pauseWhileReconnectingBetweenAttemptsGoesOffline() async throws {
        let sandbox = TestSandbox()
        sandbox.maxReconnectDelay = .seconds(30)
        let spy = StatusSpy()
        let xpc = SpyXPCBroker()
        let ext = SpyExtensionController()
        let provider = try await SpySessionProvider(
            base: sandbox.sessionProvider()
        )
        let supervisor = SessionSupervisor(
            domain: sandbox.domain,
            // A long backoff parks the reconnect loop in its sleep so we can
            // pause between attempts deterministically.
            initialBackoff: .seconds(30),
            openSession: provider.provider(),
            xpc: xpc,
            ext: ext,
            onStatusChange: spy.handler()
        )

        try await supervisor.connect(config: try sandbox.config)

        // Fail every reconnect so the loop backs off rather than recovering.
        await provider.failNextConnects(10)
        let handler = try #require(await provider.capturedHandler)
        await handler(ConnectionError.connectionRefused)

        // Wait for the first reconnect attempt to fail; the loop is now parked
        // in its (long) backoff sleep.
        let deadline = ContinuousClock.now + .seconds(5)
        while await provider.callCount < 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(await provider.callCount == 2)

        // Pausing cancels the backoff and settles offline without another
        // attempt, and without a second suspend: the domain is already
        // suspended from the loss, and a redundant suspend is a no-op.
        await supervisor.pause()

        #expect(await provider.callCount == 2)
        #expect(await xpc.calls == [.broker, .ready, .teardown])
        #expect(await xpc.cancelledTeardowns == 0)
        #expect(await ext.calls == [.resume, .retryUnreachable, .suspend])
        #expect(spy.statuses.last == .offline(.paused))
    }

    @Test func reconnectGoesOfflineOnPermanentFailure() async throws {
        let sandbox = TestSandbox()
        sandbox.maxReconnectDelay = .milliseconds(5)
        let spy = StatusSpy()
        let provider = try await SpySessionProvider(
            base: sandbox.sessionProvider()
        )
        let supervisor = SessionSupervisor(
            domain: sandbox.domain,
            initialBackoff: .milliseconds(1),
            openSession: provider.provider(),
            xpc: SpyXPCBroker(),
            ext: SpyExtensionController(),
            onStatusChange: spy.handler()
        )

        try await supervisor.connect(config: try sandbox.config)
        #expect(await provider.callCount == 1)

        // Arm a permanent failure (bad credentials) for the reconnect that
        // follows a lost connection.
        await provider.failNextConnects(1, with: .authenticationFailed)
        let handler = try #require(await provider.capturedHandler)
        await handler(ConnectionError.connectionRefused)

        // Settles into offline(.failed) rather than retrying.
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if spy.statuses.last == .offline(.failed(.authenticationFailed)) {
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(spy.statuses.last == .offline(.failed(.authenticationFailed)))

        // Only the single reconnect attempt ran; the permanent failure short
        // circuits the backoff loop instead of retrying.
        #expect(await provider.callCount == 2)

        // Give any errant retry a chance to fire, then confirm none did.
        try await Task.sleep(for: .milliseconds(20))
        #expect(await provider.callCount == 2)

        await supervisor.disable()
    }

    @Test func connectWithChangedHostKeyGoesOffline() async throws {
        let sandbox = TestSandbox()
        let spy = StatusSpy()
        let supervisor = SessionSupervisor(
            domain: sandbox.domain,
            openSession: try await sandbox.sessionProvider(),
            xpc: SpyXPCBroker(),
            ext: SpyExtensionController(),
            onStatusChange: spy.handler()
        )
        let served = try sandbox.config
        let changed = ConnectionError.hostKeyChanged(served.hostKey)
        let stale = ConnectionConfig(
            id: served.id,
            name: served.name,
            host: served.host,
            port: served.port,
            user: served.user,
            path: served.path,
            authMethod: served.authMethod,
            ignoreFilenames: served.ignoreFilenames,
            hostKey: unrelatedHostKey,
            poll: served.poll,
            connectTimeout: served.connectTimeout,
            maxReconnectDelay: served.maxReconnectDelay
        )

        await #expect(throws: changed) {
            try await supervisor.connect(config: stale)
        }

        #expect(spy.statuses.last == .offline(.failed(changed)))
    }

    @Test func reconnectGoesOfflineWhenHostKeyChanges() async throws {
        let sandbox = TestSandbox()
        sandbox.maxReconnectDelay = .milliseconds(5)
        let spy = StatusSpy()
        let events = Events()
        let eventStore = try makeEventStore()
        await events.persist(in: eventStore)
        let provider = try await SpySessionProvider(
            base: sandbox.sessionProvider()
        )
        let supervisor = SessionSupervisor(
            domain: sandbox.domain,
            initialBackoff: .milliseconds(1),
            openSession: provider.provider(),
            xpc: SpyXPCBroker(),
            ext: SpyExtensionController(),
            events: events,
            onStatusChange: spy.handler()
        )
        try await supervisor.connect(config: try sandbox.config)

        let changed = ConnectionError.hostKeyChanged(unrelatedHostKey)
        await provider.failNextConnects(1, with: changed)
        let handler = try #require(await provider.capturedHandler)
        await handler(ConnectionError.connectionRefused)

        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if spy.statuses.last == .offline(.failed(changed)) { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(spy.statuses.last == .offline(.failed(changed)))
        #expect(await provider.callCount == 2)
        await expect(eventually: {
            await MainActor.run {
                eventStore.savedEvents.contains {
                    $0.level == .error && $0.detail == changed.detail
                }
            }
        })

        try await Task.sleep(for: .milliseconds(20))
        #expect(await provider.callCount == 2)

        await supervisor.disable()
    }

    @Test func reconnectFromOfflineRetriesUntilConnectSucceeds()
        async throws
    {
        let sandbox = TestSandbox()
        sandbox.maxReconnectDelay = .milliseconds(5)
        let provider = try await SpySessionProvider(
            base: sandbox.sessionProvider(),
            failuresBeforeSuccess: 2
        )
        let supervisor = SessionSupervisor(
            domain: sandbox.domain,
            initialBackoff: .milliseconds(1),
            openSession: provider.provider(),
            xpc: SpyXPCBroker(),
            ext: SpyExtensionController(),
            onStatusChange: { _ in }
        )

        await supervisor.reconnect(config: try sandbox.config)

        try await waitUntilOnline(supervisor)
        #expect(await provider.callCount == 3)

        await supervisor.disable()
    }

    @Test func reconnectFromOfflineEmitsReconnectingThenOnline()
        async throws
    {
        let sandbox = TestSandbox()
        sandbox.maxReconnectDelay = .milliseconds(5)
        let spy = StatusSpy()
        let provider = try await SpySessionProvider(
            base: sandbox.sessionProvider(),
            failuresBeforeSuccess: 1
        )
        let supervisor = SessionSupervisor(
            domain: sandbox.domain,
            initialBackoff: .milliseconds(1),
            openSession: provider.provider(),
            xpc: SpyXPCBroker(),
            ext: SpyExtensionController(),
            onStatusChange: spy.handler()
        )

        await supervisor.reconnect(config: try sandbox.config)

        try await waitUntilOnline(supervisor)
        #expect(spy.statuses.first == .reconnecting(nil, nextAttempt: nil))
        let sawReconnectingWithError = spy.statuses.contains { status in
            if case .reconnecting(.connectionRefused, let nextAttempt) = status {
                return nextAttempt != nil
            }
            return false
        }
        #expect(sawReconnectingWithError)
        #expect(spy.statuses.last == .online)

        await supervisor.disable()
    }

    @Test func reconnectFromOfflineGoesOfflineOnPermanentFailure()
        async throws
    {
        let sandbox = TestSandbox()
        sandbox.maxReconnectDelay = .milliseconds(5)
        let spy = StatusSpy()
        let provider = try await SpySessionProvider(
            base: sandbox.sessionProvider()
        )
        let supervisor = SessionSupervisor(
            domain: sandbox.domain,
            initialBackoff: .milliseconds(1),
            openSession: provider.provider(),
            xpc: SpyXPCBroker(),
            ext: SpyExtensionController(),
            onStatusChange: spy.handler()
        )
        await provider.failNextConnects(1, with: .authenticationFailed)

        await supervisor.reconnect(config: try sandbox.config)

        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if spy.statuses.last == .offline(.failed(.authenticationFailed)) {
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(spy.statuses.last == .offline(.failed(.authenticationFailed)))
        try await Task.sleep(for: .milliseconds(20))
        #expect(await provider.callCount == 1)
    }

    @Test func reconnectWhileOnlineDoesNothing() async throws {
        let sandbox = TestSandbox()
        sandbox.maxReconnectDelay = .milliseconds(5)
        let spy = StatusSpy()
        let provider = try await SpySessionProvider(
            base: sandbox.sessionProvider()
        )
        let supervisor = SessionSupervisor(
            domain: sandbox.domain,
            initialBackoff: .milliseconds(1),
            openSession: provider.provider(),
            xpc: SpyXPCBroker(),
            ext: SpyExtensionController(),
            onStatusChange: spy.handler()
        )
        try await supervisor.connect(config: try sandbox.config)

        await supervisor.reconnect(config: try sandbox.config)

        try await Task.sleep(for: .milliseconds(20))
        #expect(await provider.callCount == 1)
        #expect(spy.statuses == [.connecting, .online])

        await supervisor.disable()
    }

    @Test func reconfigureFromPausedReconnectsWithNewConfig() async throws {
        let sandbox = TestSandbox()
        let xpc = SpyXPCBroker()
        let ext = SpyExtensionController()
        let provider = try await SpySessionProvider(
            base: sandbox.sessionProvider()
        )
        let supervisor = SessionSupervisor(
            domain: sandbox.domain,
            openSession: provider.provider(),
            xpc: xpc,
            ext: ext,
            onStatusChange: { _ in }
        )

        try await supervisor.connect(config: try sandbox.config)
        #expect(await provider.callCount == 1)
        #expect(await provider.capturedConfig?.name == sandbox.name)

        await supervisor.pause()

        // Edit the profile in place (a new display name) and reconnect.
        let original = try sandbox.config
        let edited = ConnectionConfig(
            id: original.id,
            name: "reconfigured",
            host: original.host,
            port: original.port,
            user: original.user,
            path: original.path,
            authMethod: original.authMethod,
            ignoreFilenames: original.ignoreFilenames,
            hostKey: original.hostKey,
            poll: original.poll,
            connectTimeout: original.connectTimeout,
            maxReconnectDelay: original.maxReconnectDelay
        )
        try await supervisor.connect(config: edited)
        try await waitUntilOnline(supervisor)

        // Reconnected with the edited config, and the domain was never
        // removed, so the cache survives.
        #expect(await provider.callCount == 2)
        #expect(await provider.capturedConfig?.name == "reconfigured")
        #expect(await ext.calls.contains(.remove) == false)

        await supervisor.disable()
    }

    @Test func connectFailureEmitsFailedOfflineWithoutReconnecting()
        async throws
    {
        let sandbox = TestSandbox()
        let spy = StatusSpy()
        let provider = try await SpySessionProvider(
            base: sandbox.sessionProvider(),
            failuresBeforeSuccess: 1
        )
        let supervisor = SessionSupervisor(
            domain: sandbox.domain,
            openSession: provider.provider(),
            xpc: SpyXPCBroker(),
            ext: SpyExtensionController(),
            onStatusChange: spy.handler()
        )

        // An initial connect failure surfaces as .offline(.failed) and does
        // not enter the reconnect loop; only a lost connection retries.
        await #expect(throws: ConnectionError.connectionRefused) {
            try await supervisor.connect(config: try sandbox.config)
        }

        #expect(
            spy.statuses == [
                .connecting, .offline(.failed(.connectionRefused)),
            ]
        )
    }

    @Test func connectionLostEmitsReconnectingWithErrorThenOnline()
        async throws
    {
        let sandbox = TestSandbox()
        sandbox.maxReconnectDelay = .milliseconds(5)
        let spy = StatusSpy()
        let provider = try await SpySessionProvider(
            base: sandbox.sessionProvider()
        )
        let supervisor = SessionSupervisor(
            domain: sandbox.domain,
            initialBackoff: .milliseconds(1),
            openSession: provider.provider(),
            xpc: SpyXPCBroker(),
            ext: SpyExtensionController(),
            onStatusChange: spy.handler()
        )

        try await supervisor.connect(config: try sandbox.config)

        // Arm one failure so the first reconnect attempt fails, surfacing the
        // error and a scheduled next attempt before the retry succeeds.
        await provider.failNextConnects(1)
        let handler = try #require(await provider.capturedHandler)
        await handler(ConnectionError.connectionRefused)

        try await waitUntilOnline(supervisor)

        let sawReconnectingWithError = spy.statuses.contains { status in
            if case .reconnecting(.connectionRefused, let nextAttempt) = status {
                return nextAttempt != nil
            }
            return false
        }
        #expect(sawReconnectingWithError)

        #expect(spy.statuses.last == .online)

        await supervisor.disable()
    }

    @Test func disableWhileReconnectingCancelsAndRemoves() async throws {
        let sandbox = TestSandbox()
        sandbox.maxReconnectDelay = .seconds(30)
        let spy = StatusSpy()
        let xpc = SpyXPCBroker()
        let ext = SpyExtensionController()
        let provider = try await SpySessionProvider(
            base: sandbox.sessionProvider()
        )
        let supervisor = SessionSupervisor(
            domain: sandbox.domain,
            // A long backoff parks the reconnect loop in its sleep so we can
            // disable between attempts deterministically.
            initialBackoff: .seconds(30),
            openSession: provider.provider(),
            xpc: xpc,
            ext: ext,
            onStatusChange: spy.handler()
        )

        try await supervisor.connect(config: try sandbox.config)

        // Fail every reconnect so the loop backs off rather than recovering.
        await provider.failNextConnects(10)
        let handler = try #require(await provider.capturedHandler)
        await handler(ConnectionError.connectionRefused)

        // Wait for the first reconnect attempt to fail; the loop is now parked
        // in its (long) backoff sleep.
        let deadline = ContinuousClock.now + .seconds(5)
        while await provider.callCount < 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(await provider.callCount == 2)

        // Disabling cancels the backoff and settles offline without another
        // attempt. Unlike pause, disable removes the domain; the teardown
        // already happened at the connection loss, so no second suspend fires.
        await supervisor.disable()

        #expect(await provider.callCount == 2)
        #expect(await xpc.calls == [.broker, .ready, .teardown])
        #expect(await xpc.cancelledTeardowns == 0)
        #expect(await ext.calls == [.resume, .retryUnreachable, .suspend, .remove])
        #expect(spy.statuses.last == .offline(.disabled))
    }

    @Test func pauseFromOnlineEmitsDisconnectingThenOffline() async throws {
        let sandbox = TestSandbox()
        let spy = StatusSpy()
        let provider = try await SpySessionProvider(
            base: sandbox.sessionProvider()
        )
        let supervisor = SessionSupervisor(
            domain: sandbox.domain,
            openSession: provider.provider(),
            xpc: SpyXPCBroker(),
            ext: SpyExtensionController(),
            onStatusChange: spy.handler()
        )

        try await supervisor.connect(config: try sandbox.config)
        await supervisor.pause()

        // Pausing an online connection passes through .disconnecting before
        // settling offline, so consumers can render the teardown.
        #expect(
            spy.statuses == [
                .connecting, .online, .disconnecting(.paused),
                .offline(.paused),
            ]
        )
    }

    @Test func disableFromOnlineEmitsDisconnectingThenOffline() async throws {
        let sandbox = TestSandbox()
        let spy = StatusSpy()
        let provider = try await SpySessionProvider(
            base: sandbox.sessionProvider()
        )
        let supervisor = SessionSupervisor(
            domain: sandbox.domain,
            openSession: provider.provider(),
            xpc: SpyXPCBroker(),
            ext: SpyExtensionController(),
            onStatusChange: spy.handler()
        )

        try await supervisor.connect(config: try sandbox.config)
        await supervisor.disable()

        #expect(
            spy.statuses == [
                .connecting, .online, .disconnecting(.disabled),
                .offline(.disabled),
            ]
        )
    }

    @Test func disableWhileDisconnectingRemovesWithoutWaiting() async throws {
        let sandbox = TestSandbox()
        let spy = StatusSpy()
        let ext = SpyExtensionController()
        let supervisor = try await SessionSupervisor(
            domain: sandbox.domain,
            openSession: sandbox.sessionProvider(),
            xpc: SpyXPCBroker(),
            ext: ext,
            onStatusChange: spy.handler()
        )
        try await supervisor.connect(config: try sandbox.config)
        await ext.holdSuspends()
        let pauseTask = Task { await supervisor.pause() }
        await ext.waitUntilSuspending()

        await supervisor.disable()

        #expect(await ext.calls == [.resume, .retryUnreachable, .suspend, .remove])
        #expect(await supervisor.status == .disconnecting(.disabled))

        await ext.releaseSuspend()
        await pauseTask.value

        #expect(
            spy.statuses == [
                .connecting, .online, .disconnecting(.paused),
                .disconnecting(.disabled), .offline(.disabled),
            ]
        )
    }

    @Test func disableFromPausedRemovesDomain() async throws {
        let sandbox = TestSandbox()
        let spy = StatusSpy()
        let xpc = SpyXPCBroker()
        let ext = SpyExtensionController()
        let provider = try await SpySessionProvider(
            base: sandbox.sessionProvider()
        )
        let supervisor = SessionSupervisor(
            domain: sandbox.domain,
            openSession: provider.provider(),
            xpc: xpc,
            ext: ext,
            onStatusChange: spy.handler()
        )

        // Pause leaves the domain suspended (not removed): the UI still lets
        // the user toggle a paused connection off, which disables it.
        try await supervisor.connect(config: try sandbox.config)
        await supervisor.pause()

        // Disabling a paused connection must still remove the suspended domain
        // rather than leaking it. The session was already torn down at pause,
        // so no second teardown/suspend fires.
        await supervisor.disable()

        #expect(await xpc.calls == [.broker, .ready, .teardown])
        #expect(await xpc.cancelledTeardowns == 0)
        #expect(await ext.calls == [.resume, .retryUnreachable, .suspend, .remove])
        #expect(spy.statuses.last == .offline(.disabled))
    }

    @Test func disableFromFailedRemovesDomain() async throws {
        let sandbox = TestSandbox()
        sandbox.maxReconnectDelay = .milliseconds(5)
        let spy = StatusSpy()
        let xpc = SpyXPCBroker()
        let ext = SpyExtensionController()
        let provider = try await SpySessionProvider(
            base: sandbox.sessionProvider()
        )
        let supervisor = SessionSupervisor(
            domain: sandbox.domain,
            initialBackoff: .milliseconds(1),
            openSession: provider.provider(),
            xpc: xpc,
            ext: ext,
            onStatusChange: spy.handler()
        )

        // Drive the supervisor into offline(.failed) by losing the connection
        // and letting the reconnect hit a permanent failure. The domain was
        // registered while online and is left suspended, not removed.
        try await supervisor.connect(config: try sandbox.config)
        await provider.failNextConnects(1, with: .authenticationFailed)
        let handler = try #require(await provider.capturedHandler)
        await handler(ConnectionError.connectionRefused)

        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if spy.statuses.last == .offline(.failed(.authenticationFailed)) {
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(spy.statuses.last == .offline(.failed(.authenticationFailed)))

        // Disabling the failed connection removes the suspended domain; the
        // teardown already happened at the connection loss, so there is no
        // second teardown/suspend.
        await supervisor.disable()

        #expect(await xpc.calls == [.broker, .ready, .teardown])
        #expect(await xpc.cancelledTeardowns == 0)
        #expect(await ext.calls == [.resume, .retryUnreachable, .suspend, .remove])
        #expect(spy.statuses.last == .offline(.disabled))
    }

    @Test func pauseFromFailedSuspendsAsPaused() async throws {
        let sandbox = TestSandbox()
        sandbox.maxReconnectDelay = .milliseconds(5)
        let spy = StatusSpy()
        let xpc = SpyXPCBroker()
        let ext = SpyExtensionController()
        let provider = try await SpySessionProvider(
            base: sandbox.sessionProvider()
        )
        let supervisor = SessionSupervisor(
            domain: sandbox.domain,
            initialBackoff: .milliseconds(1),
            openSession: provider.provider(),
            xpc: xpc,
            ext: ext,
            onStatusChange: spy.handler()
        )

        try await supervisor.connect(config: try sandbox.config)
        await provider.failNextConnects(1, with: .authenticationFailed)
        let handler = try #require(await provider.capturedHandler)
        await handler(ConnectionError.connectionRefused)

        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if spy.statuses.last == .offline(.failed(.authenticationFailed)) {
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(spy.statuses.last == .offline(.failed(.authenticationFailed)))

        await supervisor.pause()

        #expect(await xpc.calls == [.broker, .ready, .teardown])
        #expect(await xpc.cancelledTeardowns == 0)
        #expect(await ext.calls == [.resume, .retryUnreachable, .suspend, .suspend])
        #expect(spy.statuses.last == .offline(.paused))
    }

    @Test func refusedExtensionWhileConnectingSuspendsAndGoesOffline()
        async throws
    {
        let sandbox = TestSandbox()
        let xpc = SpyXPCBroker()
        let ext = SpyExtensionController()
        let provider = try await SpySessionProvider(
            base: sandbox.sessionProvider()
        )
        let supervisor = SessionSupervisor(
            domain: sandbox.domain,
            openSession: provider.provider(),
            xpc: xpc,
            ext: ext,
            onStatusChange: { _ in }
        )
        await xpc.failNextBroker(otherExtension: otherExtension)

        _ = try? await supervisor.connect(config: try sandbox.config)

        try await waitUntil(
            supervisor,
            is: .offline(.xpcUnreachable(otherExtension: otherExtension))
        )
        #expect(await xpc.calls == [.broker, .teardown])
        // No retry signal: File Provider would retry against an extension
        // that isn't attached, fail again, and back off.
        #expect(await ext.calls == [.resume, .suspend])
        #expect(await provider.callCount == 1)
    }

    @Test func refusedExtensionWhileOnlineSuspendsAndGoesOffline() async throws {
        let sandbox = TestSandbox()
        let xpc = SpyXPCBroker()
        let ext = SpyExtensionController()
        let provider = try await SpySessionProvider(
            base: sandbox.sessionProvider()
        )
        let supervisor = SessionSupervisor(
            domain: sandbox.domain,
            openSession: provider.provider(),
            xpc: xpc,
            ext: ext,
            onStatusChange: { _ in }
        )
        try await supervisor.connect(config: try sandbox.config)

        let onUnreachable = try #require(await xpc.onUnreachable)
        onUnreachable(otherExtension)

        try await waitUntil(
            supervisor,
            is: .offline(.xpcUnreachable(otherExtension: otherExtension))
        )
        #expect(await xpc.calls == [.broker, .ready, .teardown])
        #expect(await ext.calls == [.resume, .retryUnreachable, .suspend])
        #expect(await provider.callCount == 1)
    }

    @Test func pauseFromRefusedExtensionSuspendsAsPaused() async throws {
        let sandbox = TestSandbox()
        let xpc = SpyXPCBroker()
        let ext = SpyExtensionController()
        let supervisor = try await SessionSupervisor(
            domain: sandbox.domain,
            openSession: sandbox.sessionProvider(),
            xpc: xpc,
            ext: ext,
            onStatusChange: { _ in }
        )
        await xpc.failNextBroker(otherExtension: otherExtension)
        _ = try? await supervisor.connect(config: try sandbox.config)
        try await waitUntil(
            supervisor,
            is: .offline(.xpcUnreachable(otherExtension: otherExtension))
        )

        await supervisor.pause()

        #expect(await ext.calls == [.resume, .suspend, .suspend])
        #expect(await supervisor.status == .offline(.paused))
    }

    @Test func unreachableExtensionWhileConnectingSuspendsAndGoesOffline()
        async throws
    {
        let sandbox = TestSandbox()
        let xpc = SpyXPCBroker()
        let ext = SpyExtensionController()
        let provider = try await SpySessionProvider(
            base: sandbox.sessionProvider()
        )
        let supervisor = SessionSupervisor(
            domain: sandbox.domain,
            openSession: provider.provider(),
            xpc: xpc,
            ext: ext,
            onStatusChange: { _ in }
        )
        await xpc.failNextBroker(otherExtension: nil)

        _ = try? await supervisor.connect(config: try sandbox.config)

        try await waitUntil(
            supervisor,
            is: .offline(.xpcUnreachable(otherExtension: nil))
        )
        #expect(await xpc.calls == [.broker, .teardown])
        #expect(await ext.calls == [.resume, .suspend])
        #expect(await provider.callCount == 1)
    }

    @Test func updateAppliesLiveSettingsToTheOnlineSession() async throws {
        let sandbox = TestSandbox()
        let supervisor = try await SessionSupervisor(
            domain: sandbox.domain,
            openSession: sandbox.sessionProvider(),
            xpc: SpyXPCBroker(),
            ext: SpyExtensionController(),
            onStatusChange: { _ in }
        )
        try await supervisor.connect(config: try sandbox.config)

        sandbox.ignoreFilenames = [".gitignore"]
        await supervisor.update(config: try sandbox.config)

        let filenames = try await supervisor.withSession {
            await $0.ignoreFilenames
        }
        #expect(filenames == [".gitignore"])

        await supervisor.disable()
    }

    @Test func updateWhileConnectingAppliesOnceOnline() async throws {
        let sandbox = TestSandbox()
        let provider = try await SpySessionProvider(
            base: sandbox.sessionProvider(),
            gateFromCall: 1
        )
        let supervisor = SessionSupervisor(
            domain: sandbox.domain,
            openSession: provider.provider(),
            xpc: SpyXPCBroker(),
            ext: SpyExtensionController(),
            onStatusChange: { _ in }
        )
        let original = try sandbox.config
        let connecting = Task { try await supervisor.connect(config: original) }
        await provider.waitUntilGated()

        sandbox.ignoreFilenames = [".gitignore"]
        await supervisor.update(config: try sandbox.config)
        await provider.release()
        try await connecting.value

        #expect(await provider.capturedConfig?.ignoreFilenames == [".sshadowignore"])
        let filenames = try await supervisor.withSession {
            await $0.ignoreFilenames
        }
        #expect(filenames == [".gitignore"])

        await supervisor.disable()
    }

    @Test func reconnectAfterLossUsesUpdatedSettings() async throws {
        let sandbox = TestSandbox()
        sandbox.maxReconnectDelay = .milliseconds(5)
        let provider = try await SpySessionProvider(
            base: sandbox.sessionProvider()
        )
        let supervisor = SessionSupervisor(
            domain: sandbox.domain,
            initialBackoff: .milliseconds(1),
            openSession: provider.provider(),
            xpc: SpyXPCBroker(),
            ext: SpyExtensionController(),
            onStatusChange: { _ in }
        )
        try await supervisor.connect(config: try sandbox.config)

        sandbox.ignoreFilenames = [".gitignore"]
        await supervisor.update(config: try sandbox.config)
        let handler = try #require(await provider.capturedHandler)
        await handler(ConnectionError.connectionRefused)
        try await waitUntilOnline(supervisor)

        #expect(await provider.callCount == 2)
        #expect(await provider.capturedConfig?.ignoreFilenames == [".gitignore"])

        await supervisor.disable()
    }
}
