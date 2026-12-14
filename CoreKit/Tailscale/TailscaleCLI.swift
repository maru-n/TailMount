import Darwin
import Foundation

public enum TailscaleCLIError: Error, Equatable, Sendable {
    case executableNotFound
    case invalidExecutable(String)
    case timedOut
    case outputTooLarge
    case unsuccessfulExit(Int32, String)
}

public protocol TailscaleStatusReading: Sendable {
    func readStatus() async throws -> Data
}

public struct TailscaleCLI: TailscaleStatusReading {
    public static let searchPaths = [
        "/usr/local/bin/tailscale",
        "/opt/homebrew/bin/tailscale",
        "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
    ]

    public let customPath: String?
    public let timeout: Duration

    public init(customPath: String? = nil, timeout: Duration = .seconds(5)) {
        self.customPath = customPath
        self.timeout = timeout
    }

    public func executableURL() throws -> URL {
        if let customPath {
            guard customPath.hasPrefix("/"),
                FileManager.default.isExecutableFile(atPath: customPath)
            else { throw TailscaleCLIError.invalidExecutable(customPath) }
            return URL(fileURLWithPath: customPath)
        }
        guard
            let path = Self.searchPaths.first(where: {
                FileManager.default.isExecutableFile(atPath: $0)
            })
        else { throw TailscaleCLIError.executableNotFound }
        return URL(fileURLWithPath: path)
    }

    public func readStatus() async throws -> Data {
        var environment = ProcessInfo.processInfo.environment
        environment["TAILSCALE_BE_CLI"] = "1"
        return try await TailscaleCommand.run(
            executable: executableURL(), arguments: ["status", "--json"],
            environment: environment, timeout: timeout
        )
    }
}

/// Only the cancellation bit crosses threads. Process and file handles stay on
/// the worker queue. File-backed output avoids pipe deadlocks on large tailnets.
private final class CommandCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() { lock.withLock { cancelled = true } }
    var isCancelled: Bool { lock.withLock { cancelled } }
}

enum TailscaleCommand {
    static func run(
        executable: URL, arguments: [String], environment: [String: String],
        timeout: Duration, outputLimit: Int = 4 * 1024 * 1024
    ) async throws -> Data {
        let cancellation = CommandCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(
                        with: Result {
                            try execute(
                                executable: executable, arguments: arguments,
                                environment: environment,
                                timeout: timeout, outputLimit: outputLimit,
                                cancellation: cancellation
                            )
                        })
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    private static func execute(
        executable: URL, arguments: [String], environment: [String: String],
        timeout: Duration, outputLimit: Int, cancellation: CommandCancellation
    ) throws -> Data {
        if cancellation.isCancelled { throw CancellationError() }
        guard timeout > .zero else { throw TailscaleCLIError.timedOut }
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent("tailmount-cli-\(UUID())")
        try fm.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        defer { try? fm.removeItem(at: directory) }
        let stdoutURL = directory.appendingPathComponent("stdout")
        let stderrURL = directory.appendingPathComponent("stderr")
        try Data().write(to: stdoutURL)
        try Data().write(to: stderrURL)
        let stdout = try FileHandle(forWritingTo: stdoutURL)
        let stderr = try FileHandle(forWritingTo: stderrURL)
        defer {
            try? stdout.close()
            try? stderr.close()
        }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdout
        process.standardError = stderr
        let deadline = ContinuousClock.now.advanced(by: timeout)
        try process.run()
        defer { stop(process) }
        while process.isRunning {
            if cancellation.isCancelled { throw CancellationError() }
            if ContinuousClock.now >= deadline { throw TailscaleCLIError.timedOut }
            if try size(stdoutURL) + size(stderrURL) > outputLimit {
                throw TailscaleCLIError.outputTooLarge
            }
            usleep(10_000)
        }
        if cancellation.isCancelled { throw CancellationError() }
        if try size(stdoutURL) + size(stderrURL) > outputLimit {
            throw TailscaleCLIError.outputTooLarge
        }
        guard process.terminationStatus == 0 else {
            let detail = String(decoding: try Data(contentsOf: stderrURL), as: UTF8.self)
            throw TailscaleCLIError.unsuccessfulExit(
                process.terminationStatus, String(detail.prefix(2048)))
        }
        return try Data(contentsOf: stdoutURL)
    }

    private static func size(_ url: URL) throws -> Int {
        // URL.resourceValues caches file size, which misses a growing output file.
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.size] as? NSNumber)?.intValue ?? 0
    }

    private static func stop(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(200))
        while process.isRunning && ContinuousClock.now < deadline { usleep(10_000) }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
    }
}
