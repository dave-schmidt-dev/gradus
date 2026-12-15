import CloudKit
import Foundation
@testable import GradusiOS
import GradusKit
import Testing

private func dashboardPreferenceDefaults(_ test: String = #function) -> UserDefaults {
    scratchDefaults("dashboard-preferences", test)!
}

private func dashboardPreferenceCache() -> FileLocalCacheStore {
    FileLocalCacheStore(
        directory: FileManager.default.temporaryDirectory.appendingPathComponent(
            "gradus-dashboard-preferences-\(UUID().uuidString)", isDirectory: true
        )
    )
}

private let fixedTestDate = Date(timeIntervalSince1970: 1_785_000_000)

@Test func requiredICloudMigrationPreservesLegacyPresenceAndPrecedence() throws {
    let suite = scratchSuiteName("required-icloud")
    let defaults = try #require(scratchDefaults(named: suite))
    defer { removeScratchDefaultsSuite(suite) }
    defaults.set(false, forKey: DashboardViewModel.syncEnabledKey)
    #expect(
        RequiredICloudMigration.migrate(defaults: defaults, legacyKey: DashboardViewModel.syncEnabledKey)
            == .awaitingConfirmation
    )
    #expect(defaults.object(forKey: DashboardViewModel.syncEnabledKey) == nil)

    let trueSuite = scratchSuiteName("required-icloud-true")
    let trueDefaults = try #require(scratchDefaults(named: trueSuite))
    defer { removeScratchDefaultsSuite(trueSuite) }
    trueDefaults.set(true, forKey: DashboardViewModel.syncEnabledKey)
    #expect(
        RequiredICloudMigration.migrate(defaults: trueDefaults, legacyKey: DashboardViewModel.syncEnabledKey)
            == .confirmed
    )

    defaults.set(true, forKey: DashboardViewModel.syncEnabledKey)
    defaults.set(RequiredICloudMode.awaitingConfirmation.rawValue, forKey: RequiredICloudMigration.modeKey)
    #expect(
        RequiredICloudMigration.migrate(defaults: defaults, legacyKey: DashboardViewModel.syncEnabledKey)
            == .awaitingConfirmation
    )
}

@Test func requiredICloudMigrationFreshAndInterruptedWritesAreDeterministic() throws {
    let freshSuite = scratchSuiteName("required-icloud-fresh")
    let fresh = try #require(scratchDefaults(named: freshSuite))
    defer { removeScratchDefaultsSuite(freshSuite) }
    #expect(
        RequiredICloudMigration.migrate(defaults: fresh, legacyKey: DashboardViewModel.syncEnabledKey)
            == .confirmed
    )

    let interruptedSuite = scratchSuiteName("required-icloud-interrupted")
    let interrupted = try #require(scratchDefaults(named: interruptedSuite))
    defer { removeScratchDefaultsSuite(interruptedSuite) }
    interrupted.set(false, forKey: DashboardViewModel.syncEnabledKey)
    let interruptedMode = RequiredICloudMigration.migrate(
        defaults: interrupted,
        legacyKey: DashboardViewModel.syncEnabledKey,
        writeMode: { _, _ in }
    )
    #expect(interruptedMode == .awaitingConfirmation)
    #expect(interrupted.object(forKey: DashboardViewModel.syncEnabledKey) as? Bool == false)
    #expect(interrupted.object(forKey: RequiredICloudMigration.modeKey) == nil)
    #expect(
        RequiredICloudMigration.migrate(defaults: interrupted, legacyKey: DashboardViewModel.syncEnabledKey)
            == .awaitingConfirmation
    )
    #expect(interrupted.object(forKey: DashboardViewModel.syncEnabledKey) == nil)
}

@MainActor
@Test func requiredICloudModeConfirmsAndSurvivesRelaunch() throws {
    let suite = scratchSuiteName("required-icloud-relaunch")
    let defaults = try #require(scratchDefaults(named: suite))
    defer { removeScratchDefaultsSuite(suite) }
    let cache = dashboardPreferenceCache()
    defaults.set(false, forKey: DashboardViewModel.syncEnabledKey)

    let awaiting = DashboardViewModel(cache: cache, userDefaults: defaults)
    #expect(awaiting.requiredICloudMode == .awaitingConfirmation)
    #expect(!awaiting.syncEnabled)
    awaiting.syncEnabled = true

    let relaunched = DashboardViewModel(cache: cache, userDefaults: defaults)
    #expect(relaunched.requiredICloudMode == .confirmed)
    #expect(relaunched.syncEnabled)
    #expect(defaults.object(forKey: DashboardViewModel.syncEnabledKey) == nil)
    #expect(
        defaults.integer(forKey: DashboardViewModel.requiredICloudModeVersionKey)
            == DashboardViewModel.requiredICloudModeVersion
    )
}

@MainActor
@Test func showExhaustedDefaultsVisibleAndPreferencesPersistLocally() throws {
    let defaults = dashboardPreferenceDefaults()
    let cache = dashboardPreferenceCache()
    let exhausted = ProviderStatus(
        providerName: "exhausted", providerDisplayName: "Exhausted", ok: true, errorMessage: nil,
        windows: [ProviderWindow(id: "weekly", percentLeft: 0, resetISO: nil, windowHours: 168, paceDelta: nil)],
        data: [:], observedAt: nil, snapshotUpdatedAt: "2026-08-04T12:00:00Z", publishedAt: Date()
    )
    try? cache.saveCachedStatuses([exhausted], syncedAt: Date())

    let viewModel = DashboardViewModel(cache: cache, userDefaults: defaults)
    #expect(viewModel.showExhausted)
    #expect(viewModel.widgetExcludedProviderNames.isEmpty)
    #expect(viewModel.providers.map(\.providerName) == ["exhausted"])

    viewModel.showExhausted = false
    viewModel.providerSortOption = .nameAZ
    viewModel.setProviderIncludedInWidget("copilot", included: false)
    let reloaded = DashboardViewModel(cache: cache, userDefaults: defaults)
    #expect(!reloaded.showExhausted)
    #expect(reloaded.providerSortOption == .nameAZ)
    #expect(reloaded.widgetExcludedProviderNames == ["copilot"])
    #expect(reloaded.providers.isEmpty)

    // Preferences remain view-model state: the provider payload has no local
    // sort/filter fields to serialize into CloudKit's ProviderStatus record.
    let payload = try JSONEncoder().encode(exhausted)
    let payloadText = try #require(String(data: payload, encoding: .utf8))
    #expect(!payloadText.contains(DashboardViewModel.providerSortOptionKey))
    #expect(!payloadText.contains(DashboardViewModel.showExhaustedKey))
    #expect(!payloadText.contains(DashboardViewModel.widgetExcludedProviderNamesKey))
}

@MainActor
@Test func connectedSourceUsesNewestPublishedMetadataEvenWhenExhaustedIsHidden() throws {
    let olderSource = SyncSource(computerName: "Older Mac", userName: "old-user")
    let newerSource = SyncSource(computerName: "Dave's MacBook Pro", userName: "dave")
    let older = ProviderStatus(
        providerName: "codex", providerDisplayName: "Codex", ok: true, errorMessage: nil,
        windows: [ProviderWindow(id: "weekly", percentLeft: 80, resetISO: nil, windowHours: 168, paceDelta: nil)],
        data: [:], observedAt: nil, snapshotUpdatedAt: "2026-08-04T12:00:00Z",
        publishedAt: fixedTestDate, syncSource: olderSource
    )
    let newerExhausted = ProviderStatus(
        providerName: "copilot", providerDisplayName: "Copilot", ok: true, errorMessage: nil,
        windows: [ProviderWindow(id: "weekly", percentLeft: 0, resetISO: nil, windowHours: 168, paceDelta: nil)],
        data: [:], observedAt: nil, snapshotUpdatedAt: "2026-08-04T12:05:00Z",
        publishedAt: fixedTestDate.addingTimeInterval(60), syncSource: newerSource
    )
    let cache = dashboardPreferenceCache()
    try cache.saveCachedStatuses([older, newerExhausted], syncedAt: fixedTestDate)
    let defaults = dashboardPreferenceDefaults()
    defaults.set(false, forKey: DashboardViewModel.showExhaustedKey)

    let viewModel = DashboardViewModel(cache: cache, userDefaults: defaults)

    #expect(viewModel.connectedSource == newerSource)
    #expect(viewModel.connectedSourcePublishedAt == newerExhausted.publishedAt)
    #expect(viewModel.providers.map(\.providerName) == ["codex"])
}

private actor RecordingCloudFetcher: CloudFetcher {
    private(set) var fetchCount = 0
    let outcome: Result<[ProviderStatus], CloudFetcherError>

    init(outcome: Result<[ProviderStatus], CloudFetcherError> = .success([])) {
        self.outcome = outcome
    }

    func fetchAll() async throws -> [ProviderStatus] {
        fetchCount += 1
        return try outcome.get()
    }
}

private func makePersistedCacheDirectory() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(
        "gradus-dashboard-cache-\(UUID().uuidString)", isDirectory: true
    )
}

private func makePersistedCachedProvider() -> ProviderStatus {
    ProviderStatus(
        providerName: "codex",
        providerDisplayName: "Codex",
        ok: true,
        errorMessage: nil,
        windows: [
            ProviderWindow(
                id: "weekly", percentLeft: 76, resetISO: "2026-08-08T09:19:00-04:00",
                windowHours: 168, paceDelta: -0.05
            )
        ],
        data: [:],
        observedAt: "2026-08-02T19:59:30-04:00",
        snapshotUpdatedAt: "2026-08-02T20:00:00-04:00",
        publishedAt: fixedTestDate
    )
}

private func makePersistedCache(
    _ statuses: [ProviderStatus] = [makePersistedCachedProvider()]
) throws -> (URL, FileLocalCacheStore) {
    let directory = makePersistedCacheDirectory()
    if !statuses.isEmpty {
        try FileLocalCacheStore(directory: directory).saveCachedStatuses(statuses, syncedAt: fixedTestDate)
    }
    return (directory, FileLocalCacheStore(directory: directory))
}

@MainActor
@Test func legacyOptOutWithPersistedCacheAwaitsConfirmationWithoutWorkAndRestoresRows() async throws {
    let cached = makePersistedCachedProvider()
    let (cacheDirectory, cache) = try makePersistedCache([cached])
    defer { try? FileManager.default.removeItem(at: cacheDirectory) }

    let suite = scratchSuiteName("required-icloud-cached")
    let defaults = try #require(scratchDefaults(named: suite))
    defer { removeScratchDefaultsSuite(suite) }
    defaults.set(false, forKey: DashboardViewModel.syncEnabledKey)

    let cloudFetcher = RecordingCloudFetcher(outcome: .success([makeStatus("remote")]))
    let zoneFetcher = MockZoneChangesFetcher(
        outcomes: [.success(changed: [makeStatus("remote")], deletedProviderNames: [], newToken: Data([1]))]
    )
    let viewModel = DashboardViewModel(
        cache: cache, fetcher: cloudFetcher, zoneChangesFetcher: zoneFetcher, userDefaults: defaults
    )
    #expect(viewModel.requiredICloudMode == .awaitingConfirmation && !viewModel.syncEnabled)
    #expect(viewModel.emptyState == .awaitingConfirmation && viewModel.providers == [cached])

    viewModel.beginAccountAvailabilityCheck()
    viewModel.accountAvailabilityCheckFailed()
    viewModel.updateAccountStatus(.available)
    await viewModel.reconcileLiveLifecycle()
    #expect(await !viewModel.sync())
    await viewModel.handleRemoteNotification()
    #expect(await cloudFetcher.fetchCount == 0 && zoneFetcher.tokensRequested.isEmpty)
    #expect(!viewModel.syncEnabled && viewModel.emptyState == .awaitingConfirmation)

    viewModel.confirmRequiredICloud()
    #expect(viewModel.requiredICloudMode == .confirmed && viewModel.syncEnabled)
    #expect(viewModel.emptyState == nil && viewModel.providers == [cached])
    #expect(cache.loadCachedStatuses() == [cached])

    let relaunched = DashboardViewModel(cache: FileLocalCacheStore(directory: cacheDirectory), userDefaults: defaults)
    #expect(relaunched.requiredICloudMode == .confirmed && relaunched.emptyState == nil)
    #expect(relaunched.providers == [cached])
}

@MainActor
@Test func sampleSessionStaysIsolatedFromAwaitingConfirmationLiveCache() throws {
    let root = makePersistedCacheDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let cached = makePersistedCachedProvider()
    let liveCache = FileLocalCacheStore(directory: root.appendingPathComponent("Live", isDirectory: true))
    try liveCache.saveCachedStatuses([cached], syncedAt: fixedTestDate)

    let liveSuite = scratchSuiteName("required-icloud-live-sample")
    let liveDefaults = try #require(scratchDefaults(named: liveSuite))
    defer { removeScratchDefaultsSuite(liveSuite) }
    liveDefaults.set(false, forKey: DashboardViewModel.syncEnabledKey)

    let sampleSuite = scratchSuiteName("required-icloud-sample-suite")
    let sampleDefaults = try #require(scratchDefaults(named: sampleSuite))
    defer { removeScratchDefaultsSuite(sampleSuite) }

    let liveViewModel = DashboardViewModel(cache: liveCache, userDefaults: liveDefaults)
    let sampleSession = SampleDataSession(
        directory: SampleDataMode.storageDirectory(baseDirectory: root),
        bundle: Bundle(for: AppDelegate.self),
        defaults: sampleDefaults,
        preferencesSuiteName: sampleSuite
    )
    #expect(sampleSession.viewModel.requiredICloudMode == .confirmed && sampleSession.viewModel.emptyState == nil)
    #expect(!sampleSession.viewModel.providers.isEmpty && !sampleSession.viewModel.hasLiveLifecycleDependencies)

    sampleSession.reset()
    #expect(liveViewModel.requiredICloudMode == .awaitingConfirmation && !liveViewModel.syncEnabled)
    #expect(liveViewModel.emptyState == .awaitingConfirmation && liveCache.loadCachedStatuses() == [cached])
}

@MainActor
@Test func transientAndAccountStatesWithPersistedCachePreserveOfflineDashboard() async throws {
    let cached = makePersistedCachedProvider()
    let (cacheDirectory, cache) = try makePersistedCache([cached])
    defer { try? FileManager.default.removeItem(at: cacheDirectory) }

    let suite = scratchSuiteName("required-icloud-offline-cached")
    let defaults = try #require(scratchDefaults(named: suite))
    defer { removeScratchDefaultsSuite(suite) }

    let viewModel = DashboardViewModel(
        cache: cache,
        fetcher: RecordingCloudFetcher(outcome: .failure(.fetchFailed)),
        zoneChangesFetcher: MockZoneChangesFetcher(outcomes: [.failure]),
        userDefaults: defaults
    )
    #expect(viewModel.iCloudAvailability == .checkingICloud && viewModel.emptyState == nil)
    viewModel.updateAccountStatus(.temporarilyUnavailable)
    #expect(viewModel.iCloudAvailability == .checkingICloud && viewModel.emptyState == nil)
    viewModel.accountAvailabilityCheckFailed()
    #expect(viewModel.iCloudAvailability == .tryAgain && viewModel.emptyState == nil)
    viewModel.updateAccountStatus(.noAccount)
    #expect(viewModel.iCloudAvailability == .noAccount && viewModel.emptyState == nil)
    viewModel.updateAccountStatus(.restricted)
    #expect(viewModel.iCloudAvailability == .restricted && viewModel.emptyState == nil)
    viewModel.updateAccountStatus(.available)
    #expect(await !viewModel.sync())
    await viewModel.handleRemoteNotification()
    #expect(viewModel.lastSyncFailed && viewModel.emptyState == nil)
    #expect(viewModel.providers == [cached] && cache.loadCachedStatuses() == [cached])
}

@MainActor
@Test func emptyCachePreservesAwaitingConfirmationAndDistinctRecoveryStates() throws {
    let (emptyDirectory, emptyCache) = try makePersistedCache([])
    defer { try? FileManager.default.removeItem(at: emptyDirectory) }

    let suite = scratchSuiteName("required-icloud-empty-states")
    let defaults = try #require(scratchDefaults(named: suite))
    defer { removeScratchDefaultsSuite(suite) }
    defaults.set(false, forKey: DashboardViewModel.syncEnabledKey)

    let viewModel = DashboardViewModel(cache: emptyCache, userDefaults: defaults)
    #expect(viewModel.emptyState == .awaitingConfirmation)
    viewModel.confirmRequiredICloud()
    #expect(viewModel.emptyState == .checkingICloud)
    viewModel.accountAvailabilityCheckFailed()
    #expect(viewModel.emptyState == .tryAgain)
    viewModel.updateAccountStatus(.noAccount)
    #expect(viewModel.emptyState == .notSignedIn)
    viewModel.updateAccountStatus(.restricted)
    #expect(viewModel.emptyState == .restricted)
    viewModel.updateAccountStatus(.available)
    #expect(viewModel.emptyState == .waitingForFirstPublish)
}
