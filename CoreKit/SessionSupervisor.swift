import Common
import FileProvider
import Foundation
import SwiftRussh

private let logger = Logger(category: "SessionSupervisor")

package actor SessionSupervisor {
    typealias StatusChangeHandler = @Sendable (ConnectionStatus) -> Void
    typealias ConnectTask = Task<Result<Void, ConnectionError>, Never>
    typealias ReconnectTask = Task<Void, Never>

    private let domain: NSFileProviderDomain

    private let initialBackoff: Duration

    private let openSession: Session.Provider
    private let xpc: XPCBroker
    private let ext: ExtensionController
    private let events: Events<ContinuousClock>
    private let onStatusChange: StatusChangeHandler
    private var log: Events<ContinuousClock>.Logger

    private lazy var service = CoreService(supervisor: self)
    typealias ConfigurationProvider = @Sendable () async throws -> ConnectionConfig
    private var demandConfiguration: ConfigurationProvider?
    private var demandTask: Task<Void, Error>?
    private var bridgeReady = false
    private let idleTimeout: Duration
    private var idleTask: Task<Void, Never>?
    private var activeRequests = 0
    private var disconnectRequested = false
    private var lastAccess = ContinuousClock.now
    private var retryAfter: ContinuousClock.Instant?
    private var savedAnchor: UInt64 = 0
    private var savedChanges: [Change] = []

    private enum State: CustomStringConvertible {
        case offline(OfflineReason)
        case disconnecting(OfflineReason)
        case connecting(ConnectTask, ConnectionConfig)
        case reconnecting(
            ReconnectTask,
            ConnectionConfig,
            ConnectionError?,
            nextAttempt: Date?
        )
        case online(Session, ConnectionConfig)

        var description: String {
            switch self {
            case .offline(let reason):
                "offline(\(reason))"
            case .disconnecting(let reason):
                "disconnecting(\(reason))"
            case .connecting:
                "connecting"
            case .reconnecting(_, _, let error, let nextAttempt):
                "reconnecting(error: \(error.map(String.init(describing:)) ?? "nil"), "
                    + "nextAttempt: \(nextAttempt.map(String.init(describing:)) ?? "nil"))"
            case .online:
                "online"
            }
        }
    }

    private var _state: State = .offline(.disabled)

    private var state: State {
        get {
            return _state
        }

        set {
            logger.info("State changed: \(_state) -> \(newValue)")
            let statusChanged = status(of: _state) != status(of: newValue)
            _state = newValue
            if statusChanged {
                onStatusChange(status(of: newValue))
            }
        }
    }

    private func status(of state: State) -> ConnectionStatus {
        switch state {
        case .offline(let reason):
            .offline(reason)
        case .disconnecting(let reason):
            .disconnecting(reason)
        case .connecting:
            .connecting
        case .reconnecting(_, _, let error, let nextAttempt):
            .reconnecting(error, nextAttempt: nextAttempt)
        case .online:
            .online
        }
    }

    var status: ConnectionStatus {
        status(of: state)
    }

    init(
        domain: NSFileProviderDomain,
        initialBackoff: Duration = .seconds(1),
        idleTimeout: Duration = .seconds(300),
        openSession: @escaping Session.Provider,
        xpc: XPCBroker? = nil,
        ext: ExtensionController? = nil,
        events: Events<ContinuousClock> = .shared,
        onStatusChange: @escaping StatusChangeHandler
    ) {
        self.domain = domain

        self.initialBackoff = initialBackoff
        self.idleTimeout = idleTimeout

        self.openSession = openSession
        self.xpc =
            xpc
            ?? DomainXPCBroker(domain: domain, extensionUrl: .builtInExtension)
        self.ext = ext ?? domain
        self.events = events
        self.onStatusChange = onStatusChange

        self.log = events.logger(for: .connection)
    }

    /// Attach the File Provider service without resolving credentials or opening SSH.
    func prepareOnDemand(configuration: @escaping ConfigurationProvider) async {
        demandConfiguration = configuration
        retryAfter = nil
        if bridgeReady {
            if case .offline = state { state = .offline(.disconnected) }
            await ext.retryUnreachable()
            return
        }
        guard case .offline = state else { return }
        state = .offline(.disconnected)
        await ext.resume()
        await xpc.broker(exporting: service) { [weak self] otherExtension in
            Task { await self?.unreachable(otherExtension: otherExtension) }
        }
        bridgeReady = await xpc.ready()
        if bridgeReady {
            await ext.retryUnreachable()
            logger.notice("On-demand File Provider ready without SSH: \(domain)")
        }
    }

    var isOnDemand: Bool { demandConfiguration != nil }

    func currentAnchorWithoutConnecting() async -> UInt64 {
        if case .online(let session, _) = state { return await session.anchor }
        return savedAnchor
    }

    func changesWithoutConnecting(since anchor: UInt64) async -> (UInt64, [Change]) {
        let pending = anchor < savedAnchor ? savedChanges : []
        if anchor >= savedAnchor { savedChanges.removeAll() }
        if case .online(let session, _) = state {
            let (latest, changes) = await session.changes(since: anchor)
            return (latest, pending + changes)
        }
        return (savedAnchor, pending)
    }

    func connect(config: ConnectionConfig) async throws(ConnectionError) {
        guard case .offline = state else { return }
        setLogSource(config)
        log.info("Connecting to \(config.name)")
        logger.notice("Connecting: \(config.detailedDescription)")

        let task: ConnectTask = Task {
            do throws(ConnectionError) {
                try await open(config: config)
                return .success(())
            } catch {
                return .failure(error)
            }
        }
        state = .connecting(task, config)

        switch await task.value {
        case .success:
            guard case .online = state else { throw .cancelled }
        case .failure(let error):
            guard case .connecting = state else { throw .cancelled }
            log.error(
                "Failed to connect to \(config.name)",
                detail: error.detail
            )
            state = .offline(.failed(error))
            throw error
        }
    }

    private func open(config: ConnectionConfig) async throws(ConnectionError) {
        let session = try await openSession(config) { [weak self] error in
            guard let self else { return }
            await self.fail(error: error)
        }
        if demandConfiguration != nil { await session.resumeAnchor(savedAnchor) }
        if demandConfiguration == nil {
            await ext.resume()
            await xpc.broker(exporting: service) { [weak self] otherExtension in
                Task { await self?.unreachable(otherExtension: otherExtension) }
            }
        }
        await session.start()

        if case .disconnecting(let reason) = state {
            await disconnect(session, reason: reason)
            return
        }

        let latest = startingConfig ?? config
        state = .online(session, latest)
        if latest != config {
            await session.update(from: latest)
        }
        if await xpc.ready() {
            await ext.retryUnreachable()
        }
        log.notice("Connected to \(config.name)")
        logger.notice("Supervisor connected: \(config)")
    }

    func reconnect(config: ConnectionConfig) {
        guard case .offline = state else { return }
        setLogSource(config)
        state = .reconnecting(
            Task { [weak self] in
                guard let self else { return }
                await reconnectLoop()
            },
            config,
            nil,
            nextAttempt: nil
        )
        logger.notice("Session reconnecting: \(config.detailedDescription)")
    }

    func disable() async {
        let wasOnDemand = demandConfiguration != nil
        demandConfiguration = nil
        bridgeReady = false
        idleTask?.cancel()
        let pendingDemand = demandTask
        pendingDemand?.cancel()
        switch state {
        case .offline:
            state = .offline(.disabled)
            break
        case .connecting(let task, _):
            await cancel(task, reason: .disabled)
        case .reconnecting(let task, _, _, _):
            await cancel(task, reason: .disabled)
        case .online(let session, _):
            await disconnect(session, reason: .disabled)
        case .disconnecting:
            state = .disconnecting(.disabled)
        }
        _ = try? await pendingDemand?.value
        if wasOnDemand { await xpc.teardown() }
        await ext.remove()
        log.notice("Disconnected from \(domain.displayName)")
        logger.notice("Supervisor disabled: \(domain)")
    }

    func pause() async {
        if let configuration = demandConfiguration {
            disconnectRequested = true
            if case .online = state {
                if activeRequests == 0 { await disconnectOnDemand(force: true) }
            } else {
                demandTask?.cancel()
                if case .connecting(let task, _) = state {
                    await cancel(task, reason: .disconnected)
                    bridgeReady = false
                    await prepareOnDemand(configuration: configuration)
                }
            }
            return
        }
        switch state {
        case .connecting(let task, _):
            await cancel(task, reason: .paused)
        case .reconnecting(let task, _, _, _):
            await cancel(task, reason: .paused)
        case .online(let session, _):
            await disconnect(session, reason: .paused)
        case .offline(.failed), .offline(.xpcUnreachable):
            state = .offline(.paused)
            await ext.suspend(
                reason: OfflineReason.paused.text,
                options: .temporary
            )
        case .offline, .disconnecting:
            logger.info("Ignored pause while in \(state)")
            return
        }
        log.notice("Paused connection to \(domain.displayName)")
        logger.notice("Supervisor paused: \(domain)")
    }

    func update(config suppliedConfig: ConnectionConfig) async {
        var newConfig = suppliedConfig
        if demandConfiguration != nil { newConfig.onDemand = true }
        retryAfter = nil
        switch state {
        case .connecting(let task, let config) where config != newConfig:
            state = .connecting(task, newConfig)
        case .reconnecting(let task, let config, let error, let nextAttempt)
        where config != newConfig:
            state = .reconnecting(
                task,
                newConfig,
                error,
                nextAttempt: nextAttempt
            )
        case .online(let session, let config) where config != newConfig:
            state = .online(session, newConfig)
            await session.update(from: newConfig)
        default:
            return
        }
        logger.notice("Live settings updated: \(newConfig.detailedDescription)")
    }

    private func fail(error: ConnectionError) async {
        guard case .online(let session, let config) = state else { return }
        log.warning("Lost connection to \(config.name)")
        if demandConfiguration != nil {
            state = .disconnecting(.failed(error))
            let (anchor, changes) = await session.changes(since: 0)
            savedAnchor = anchor
            savedChanges.append(contentsOf: changes)
            await session.stop()
            await session.close()
            state = .offline(.failed(error))
            retryAfter = .now + .seconds(30)
            return
        }
        await disconnect(session, reason: .failed(error))
        reconnect(config: config)
    }

    private func unreachable(otherExtension: URL?) async {
        bridgeReady = false
        let reason = OfflineReason.xpcUnreachable(
            otherExtension: otherExtension
        )
        switch state {
        case .connecting(let task, _):
            await cancel(task, reason: reason)
        case .reconnecting(let task, _, _, _):
            await cancel(task, reason: reason)
        case .online(let session, _):
            await disconnect(session, reason: reason)
        case .offline where demandConfiguration != nil:
            state = .offline(reason)
            return
        case .offline, .disconnecting:
            return
        }
        log.error(
            "SSHadow can't connect to its extension",
            detail: otherExtension.map {
                interferenceDetail(
                    other: $0.containingApp,
                    own: Bundle.main.bundleURL,
                    home: .userHome
                )
            } ?? "Choose How to Fix… from the SSHadow menu."
        )
        logger.notice("Supervisor went offline: \(domain): \(reason)")
    }

    private func cancel<T>(
        _ task: Task<T, Never>,
        reason: OfflineReason
    ) async {
        state = .disconnecting(reason)
        task.cancel()
        _ = await task.value
        state = .offline(disconnectingReason ?? reason)
    }

    private func disconnect(_ session: Session, reason: OfflineReason) async {
        state = .disconnecting(reason)
        await Task {
            await session.stop()
            await xpc.teardown()
            await ext.suspend(reason: reason.text, options: .temporary)
            await session.close()
        }.value
        state = .offline(disconnectingReason ?? reason)
    }

    private var startingConfig: ConnectionConfig? {
        switch state {
        case .connecting(_, let config), .reconnecting(_, let config, _, _):
            config
        case .offline, .disconnecting, .online:
            nil
        }
    }

    private var disconnectingReason: OfflineReason? {
        guard case .disconnecting(let reason) = state else { return nil }
        return reason
    }

    private func setLogSource(_ config: ConnectionConfig) {
        log = events.logger(
            for: .connection,
            source: Event.Source(name: config.name, url: config.url)
        )
    }

    private func reconnectLoop() async {
        guard var config = startingConfig else { return }
        var backoff = min(initialBackoff, config.maxReconnectDelay)
        while !Task.isCancelled {
            guard let latest = startingConfig else { break }
            config = latest
            do {
                try await open(config: config)
                break
            } catch .cancelled {
                break
            } catch let error where !error.isRetryable {
                log.error(
                    "Reconnection to \(config.name) failed",
                    detail: error.detail
                )
                state = .offline(.failed(error))
                break
            } catch {
                let nextAttempt = Date.now.addingTimeInterval(backoff.seconds)
                setReconnecting(error: error, nextAttempt: nextAttempt)
                log.warning(
                    "Reconnecting to \(config.name)",
                    detail:
                        "Next attempt at \(nextAttempt.formatted(date: .omitted, time: .shortened))"
                )
                logger.error("Connect failed; retrying in \(backoff): \(error)")
                do { try await Task.sleep(for: backoff) } catch { break }
                setReconnecting(error: error, nextAttempt: nil)
                backoff = min(backoff * 2, config.maxReconnectDelay)
            }
        }
        logger.notice("Reconnect cancelled: \(config)")
    }

    private func setReconnecting(error: ConnectionError?, nextAttempt: Date?) {
        if case .reconnecting(let task, let config, _, _) = state {
            state = .reconnecting(task, config, error, nextAttempt: nextAttempt)
        }
    }

    @discardableResult
    func withSession<T: Sendable>(
        connectIfNeeded: Bool = true,
        _ operation: @Sendable (Session) async throws -> T
    ) async throws -> T {
        if connectIfNeeded, demandConfiguration != nil {
            try await ensureDemandConnection()
        }
        guard case .online(let session, _) = state else {
            throw CoreError.serverUnreachable
        }
        activeRequests += 1
        idleTask?.cancel()
        defer {
            activeRequests -= 1
            if connectIfNeeded { lastAccess = .now }
            scheduleIdleDisconnect()
        }
        return try await operation(session)
    }

    private func ensureDemandConnection() async throws {
        if case .online = state { return }
        if let task = demandTask { return try await task.value }
        guard let configuration = demandConfiguration else {
            throw CoreError.serverUnreachable
        }
        if case .offline(.failed(let error)) = state, !error.isRetryable {
            // Keep authentication failures visible until the user updates the
            // settings or confirms the key. Do not turn them into reachability errors.
            throw error
        }
        guard retryAfter.map({ ContinuousClock.now >= $0 }) ?? true else {
            throw CoreError.serverUnreachable
        }
        let task = Task {
            do {
                var config = try await configuration()
                config.onDemand = true
                try Task.checkCancellation()
                if !self.bridgeReady {
                    await self.prepareOnDemand(configuration: configuration)
                }
                guard self.bridgeReady else { throw CoreError.serviceUnreachable }
                try await self.connect(config: config)
                self.disconnectRequested = false
            } catch {
                self.retryAfter = .now + .seconds(30)
                if self.demandConfiguration != nil, case .offline = self.state {
                    let failure = error is ConnectionConfig.ValidationError
                        ? ConnectionError.authenticationFailed : ConnectionError(from: error)
                    self.state = .offline(.failed(failure))
                }
                if let error = error as? ConnectionError,
                    [.authenticationFailed, .invalidPrivateKey].contains(error)
                {
                    NotificationCenter.default.post(name: AppDB.authenticationRequired, object: self.domain.id)
                }
                throw error
            }
        }
        demandTask = task
        defer { demandTask = nil }
        try await task.value
    }

    private func scheduleIdleDisconnect() {
        guard demandConfiguration != nil, activeRequests == 0,
            case .online = state
        else { return }
        idleTask?.cancel()
        let deadline = disconnectRequested ? ContinuousClock.now : lastAccess + idleTimeout
        idleTask = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) }
            catch { return }
            guard let self else { return }
            await self.disconnectOnDemand(force: self.disconnectRequested)
        }
    }

    private func disconnectOnDemand(force: Bool = false) async {
        guard !Task.isCancelled, activeRequests == 0,
            force || ContinuousClock.now >= lastAccess + idleTimeout,
            case .online(let session, _) = state
        else { return }
        idleTask?.cancel()
        disconnectRequested = false
        state = .disconnecting(.disconnected)
        let (anchor, changes) = await session.changes(since: 0)
        savedAnchor = anchor
        savedChanges.append(contentsOf: changes)
        await session.stop()
        await session.close()
        state = .offline(.disconnected)
        logger.notice("Idle SSH disconnected; Finder domain retained: \(domain)")
    }
}

extension Duration {
    fileprivate var seconds: TimeInterval {
        let (seconds, attoseconds) = components
        return TimeInterval(seconds) + TimeInterval(attoseconds) / 1e18
    }
}
