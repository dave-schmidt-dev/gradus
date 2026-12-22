import AppKit
import Foundation
import GradusKit
@testable import GradusMac
import Testing

@MainActor
@Suite("Gauge motif tests")
struct GaugeMotifTests {
    @Test func gaugeAssetLoadsAsUntintedTemplateImageAt18ptForMenuBar() throws {
        for name in [MenuBarGaugeIcon.assetName, MenuBarGaugeIcon.menuBarAssetName] {
            let raw = try #require(
                Bundle.main.image(forResource: NSImage.Name(name)),
                "Missing \(name) in GradusMac asset catalog"
            )
            #expect(raw.isTemplate)
        }

        let menuBarImage = try #require(MenuBarGaugeIcon.makeMenuBarNSImage())
        #expect(menuBarImage.isTemplate)
        #expect(menuBarImage.size.height == 18)
        #expect(menuBarImage.size.width == 18)
    }

    @Test func gaugeReplacementPreservesMenuBarSpokenLabels() throws {
        let gaugePresentation = MenuBarBucketPresenter.presentation(
            selection: .gauge,
            providers: [],
            snapshotUpdatedAt: nil
        )
        #expect(gaugePresentation.title == nil)
        #expect(gaugePresentation.accessibilityLabel == "Gradus usage gauge")

        let codex = ProviderEntry(
            name: "Codex",
            ok: true,
            error: nil,
            windows: [
                ProviderWindow(
                    id: "weekly",
                    percentLeft: 31,
                    resetISO: nil,
                    windowHours: 168,
                    paceDelta: nil
                )
            ],
            data: [:],
            observedAt: "2026-09-07T15:59:00Z"
        )
        let now = try #require(ISO8601DateFormatter().date(from: "2026-09-07T16:00:00Z"))
        let bucketPresentation = MenuBarBucketPresenter.presentation(
            selection: .bucket(providerName: "Codex", windowID: "weekly"),
            providers: [codex],
            snapshotUpdatedAt: "2026-09-07T15:59:00Z",
            now: now
        )
        #expect(bucketPresentation.title == "Codex W 31%")
        #expect(bucketPresentation.accessibilityLabel == "Codex weekly, 31 percent remaining")
    }
}
