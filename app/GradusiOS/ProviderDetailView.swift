import Foundation
import GradusKit
import SwiftUI

/// Provider Detail screen (P4/T4.2), pushed from a Now-screen row/hero tap
/// (`DashboardContent.selectedProviderName`): renders every window in
/// `provider.windows` at full size, using `ProviderWindowLabel` (P4/T4.1) to
/// distinguish them. This was the only surface showing every window while the
/// Now screen showed just the worst one per provider; since the dense layout
/// (INV-12) it is the full-size view of what the Now screen shows densely.
///
/// Provenance footer shows only `observed: <freshness()-derived age>`. The
/// `Screens.jsx` mockup's `source: api` / `schema: v2` shields are
/// deliberately dropped, not ported: `ProviderStatus`
/// (`GradusKit/CloudKitMapping.swift`) carries no `source`/`schema` field --
/// those two labels are static mockup decoration with no backing data on
/// this codebase's actual record type.
struct ProviderDetailView: View {
    let provider: ProviderStatus
    let now: Date
    private let tracksClock: Bool

    init(provider: ProviderStatus, tracksClock: Bool = false, now: Date = Date()) {
        self.provider = provider
        self.now = now
        self.tracksClock = tracksClock
    }

    var body: some View {
        if tracksClock {
            TimelineView(.everyMinute) { context in
                detail(now: context.date)
            }
        } else {
            detail(now: now)
        }
    }

    private func detail(now: Date) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(provider.providerDisplayName)
                    .font(.title2.bold())

                windowsBody(now: now)

                Divider()

                Text(observedFooterText(now: now))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding()
        }
        .navigationTitle(provider.providerDisplayName)
    }

    @ViewBuilder
    private func windowsBody(now: Date) -> some View {
        if !provider.windows.isEmpty || creditSummary != nil {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(Array(provider.windows.enumerated()), id: \.offset) { _, window in
                    windowCard(window, now: now)
                }
                if let credit = creditSummary {
                    Text(credit)
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(credit)
                }
                if !provider.ok,
                   !IOSProviderRetryAccessibility.isCarriedFailure(provider)
                   || IOSProviderRetryAccessibility.isClaudeRateLimited(provider)
                   || IOSProviderRetryAccessibility.isClaudeStaleCredential(provider) {
                    errorText
                }
            }
        } else if !provider.ok,
                  !IOSProviderRetryAccessibility.isCarriedFailure(provider)
                  || IOSProviderRetryAccessibility.isClaudeRateLimited(provider)
                  || IOSProviderRetryAccessibility.isClaudeStaleCredential(provider) {
            errorText
        } else if IOSProviderRetryAccessibility.isCarriedFailure(provider) {
            // A nonempty window list is retained transient data. The real
            // error remains in ProviderStatus for diagnostics/CloudKit, but
            // must not compete with the reading in the user-facing detail.
            EmptyView()
        } else {
            Text("no window data")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }

    private var errorText: some View {
        let label = IOSProviderRetryAccessibility.displayLabel(for: provider) ?? "error"
        return Text(label)
            .font(.subheadline)
            .foregroundStyle(
                IOSProviderRetryAccessibility.isRetrying(provider)
                    || IOSProviderRetryAccessibility.isStale(provider)
                    ? Color.secondary
                    : Color.red
            )
            .accessibilityLabel(label)
    }

    @ViewBuilder
    private func windowCard(_ window: ProviderWindow, now: Date) -> some View {
        if windowResetHasPassed(window, now: now) {
            VStack(alignment: .leading, spacing: 6) {
                Text(ProviderWindowLabel.label(for: window.id))
                    .font(.headline)
                Text(resetPassedMessage)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(12)
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(.secondary.opacity(0.3), lineWidth: 1)
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(ProviderWindowLabel.label(for: window.id)), \(resetPassedMessage)")
        } else {
            let color = SignalColor.forWindow(window)

            VStack(alignment: .leading, spacing: 6) {
                Text(ProviderWindowLabel.label(for: window.id))
                    .font(.headline)

                HStack {
                    UsageBar(window: window, color: color)
                    Text(percentDisplay(window.percentLeft))
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(color)
                }

                HStack(spacing: 12) {
                    if let resetISO = window.resetISO {
                        Text("reset \(friendlyResetDate(resetISO, now: now) ?? resetISO)")
                    }
                    Text(paceLabel(for: window))
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .padding(12)
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(.secondary.opacity(0.3), lineWidth: 1)
            )
        }
    }

    /// Renders `freshness(observedAt:now:)`'s result as plain text -- the
    /// only provenance the footer shows (see file doc comment). `.fresh`
    /// carries no numeric age of its own (it just means "under the stale
    /// threshold"), so it reads as "just now" rather than a fabricated
    /// number; `.stale`'s `ageDisplay` and `.unknown` render as-is.
    private func observedFooterText(now: Date) -> String {
        switch freshness(observedAt: provider.observedAt, now: now) {
        case .fresh:
            "observed: just now"
        case let .stale(ageDisplay):
            "observed: \(ageDisplay) ago"
        case .unknown:
            "observed: unknown"
        }
    }

    var creditSummary: String? {
        providerCreditSummary(provider)
    }
}
