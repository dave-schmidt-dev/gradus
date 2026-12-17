import SwiftUI

/// Usage-warning alert toggle. Kept out of `MacSettingsView`'s body so the
/// struct stays within SwiftLint's type-body limit.
extension MacSettingsView {
    var usageWarningsSection: some View {
        Section("Usage Warnings") {
            Toggle(
                "Usage warnings",
                isOn: Binding(
                    get: { viewModel.warningAlertsEnabled },
                    set: { enabled in
                        Task { await viewModel.setWarningAlertsEnabled(enabled) }
                    }
                )
            )
            .accessibilityIdentifier("settings-usage-warnings")
            Text("Alert once when a provider starts running low, even while Gradus is in the menu bar only.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if viewModel.warningAlertsEnabled, viewModel.resetNotificationAuthorization == .denied {
                Text("Notifications are blocked for Gradus. Alerts will not appear.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("settings-warning-permission-denied")
            }
        }
    }
}
