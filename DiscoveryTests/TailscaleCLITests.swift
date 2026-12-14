import Foundation
import Testing

@testable import TailMountDiscovery

struct TailscaleCLITests {
    @Test func customExecutableTakesPrecedence() throws {
        #expect(try TailscaleCLI(customPath: "/bin/echo").executableURL().path == "/bin/echo")
        #expect(throws: TailscaleCLIError.invalidExecutable("relative/path")) {
            try TailscaleCLI(customPath: "relative/path").executableURL()
        }
    }

    @Test func passesArgumentsAndGUIEnvironmentWithoutShellInterpolation() async throws {
        let script = FileManager.default.temporaryDirectory.appendingPathComponent(
            "tailmount fixture \(UUID()).sh")
        defer { try? FileManager.default.removeItem(at: script) }
        try Data("#!/bin/sh\nprintf '%s|%s|%s' \"$TAILSCALE_BE_CLI\" \"$1\" \"$2\"\n".utf8).write(
            to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let output = try await TailscaleCLI(customPath: script.path).readStatus()
        #expect(String(decoding: output, as: UTF8.self) == "1|status|--json")
    }

    @Test func nonzeroExitIsNotParsedAsEmptyStatus() async {
        await #expect(throws: TailscaleCLIError.unsuccessfulExit(7, "failed")) {
            try await command("printf failed >&2; exit 7")
        }
    }

    @Test func timesOutEvenWhenProcessIgnoresSIGTERM() async {
        let start = ContinuousClock.now
        await #expect(throws: TailscaleCLIError.timedOut) {
            try await command("trap '' TERM; while :; do :; done", timeout: .milliseconds(50))
        }
        #expect(ContinuousClock.now - start < .seconds(2))
    }

    @Test func cancellationStopsTheProcess() async throws {
        let task = Task { try await command("while :; do :; done", timeout: .seconds(30)) }
        try await Task.sleep(for: .milliseconds(30))
        let start = ContinuousClock.now
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(ContinuousClock.now - start < .seconds(2))
    }

    @Test func limitsOutputAndDoesNotDeadlockOnFullPipes() async {
        await #expect(throws: TailscaleCLIError.outputTooLarge) {
            try await command("while :; do printf 'long output'; done", outputLimit: 1024)
        }
    }

    private func command(
        _ script: String, timeout: Duration = .seconds(2), outputLimit: Int = 1024 * 1024
    ) async throws -> Data {
        try await TailscaleCommand.run(
            executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script],
            environment: [:], timeout: timeout, outputLimit: outputLimit
        )
    }
}
