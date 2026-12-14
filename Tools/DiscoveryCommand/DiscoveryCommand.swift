import Darwin
import Foundation
import TailMountDiscovery

@main
struct DiscoveryCommand {
    static func main() async {
        do {
            try await run()
        } catch {
            let message = "tailmount-discover: \(error)\n"
            FileHandle.standardError.write(Data(message.utf8))
            exit(EXIT_FAILURE)
        }
    }

    private static func run() async throws {
        var arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.contains("--help") {
            print("Usage: tailmount-discover [--cli /absolute/path] [--probe]")
            print("Reads Tailscale status. --probe checks TCP ports without SSH authentication.")
            print("Does not register Finder domains, save profiles, or modify remote files.")
            return
        }
        var customPath: String?
        var probe = false
        while !arguments.isEmpty {
            let argument = arguments.removeFirst()
            switch argument {
            case "--probe": probe = true
            case "--cli" where !arguments.isEmpty: customPath = arguments.removeFirst()
            default:
                throw CommandError.invalidArgument(argument)
            }
        }
        let discovery = TailscaleDiscovery(reader: TailscaleCLI(customPath: customPath))
        let snapshot = try await discovery.refresh(probePorts: probe)
        print("Tailscale: \(snapshot.backendState)")
        print(
            "Devices: \(snapshot.devices.count); online: \(snapshot.devices.filter(\.online).count)"
        )
        if probe {
            print("SSH candidates: \(snapshot.devices.filter { $0.sshReachable == true }.count)")
        }
        print("Complete snapshot: \(snapshot.canReconcileRemovals)")
    }

    enum CommandError: Error {
        case invalidArgument(String)
    }
}
