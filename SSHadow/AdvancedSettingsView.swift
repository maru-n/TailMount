import CoreKit
import SwiftUI

struct AdvancedSettingsView: View {
    @Bindable var settings: SettingsModel

    var body: some View {
        Form {
            Section {
                DurationPicker(
                    title: "Connection Timeout",
                    seconds: $settings.connectTimeoutSeconds,
                    defaultValue: SettingsModel.defaultConnectTimeout,
                    choices: [10, 15, 30, 60, 120, 300]
                )
                .accessibilityIdentifier("connectTimeoutPicker")
            } header: {
                Text("Connection")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(
                        "The timeout limits how long TailMount waits for the server. Failed connections are retried only when files are requested, with a short delay between attempts."
                    )
                    .foregroundStyle(.secondary)
                    AppliesOnRestartNote()
                }
            }
        }
        .formStyle(.grouped)
    }
}
