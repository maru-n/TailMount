import CoreKit
import SwiftUI

struct GeneralSettingsView: View {
    @Bindable var settings: SettingsModel

    private var ignoreFilenames: Binding<[String]> {
        Binding(
            get: { settings.effectiveIgnoreFilenames },
            set: { settings.ignoreFilenames = $0 }
        )
    }

    private var ignoreFilesError: ConnectionConfig.ValidationError? {
        do {
            try settings.validate()
            return nil
        } catch {
            return error
        }
    }

    var body: some View {
        Form {
            OpenAtLoginSection()

            Section("Tailscale") {
                TextField("Default SSH Username", text: Binding(
                    get: { settings.defaultSSHUser ?? "" },
                    set: { settings.defaultSSHUser = $0.isEmpty ? nil : $0 }
                ), prompt: Text(settings.effectiveDefaultSSHUser))
                TextField("Tailscale CLI Path (optional)", text: Binding(
                    get: { settings.tailscaleCLIPath ?? "" },
                    set: { settings.tailscaleCLIPath = $0.isEmpty ? nil : $0 }
                ))
                Text("Devices are discovered every 60 seconds. Each device can override the SSH username and authentication method.")
                    .foregroundStyle(.secondary)
            }

            Section("On-Demand Access") {
                Text("Opening a device in Finder connects over SSH. Connections close after 5 minutes without file access; active transfers stay connected.")
                Text("Folders refresh when opened. TailMount does not scan the entire server in the background.")
                    .foregroundStyle(.secondary)
            }

            IgnoreFilesSection(
                customizes: $settings.customizesIgnoreFiles,
                filenames: ignoreFilenames,
                inheritedNote: "These are TailMount's defaults.",
                error: ignoreFilesError
            ) {
                Text("Connections use these unless they customize their own.")
            }
        }
        .formStyle(.grouped)
    }

}
