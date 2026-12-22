import Foundation
@testable import GradusKit
import Testing

@Test func nilObservedAtIsUnknown() {
    #expect(freshness(observedAt: nil, now: Date()) == .unknown)
}

@Test func malformedObservedAtIsUnknown() {
    #expect(freshness(observedAt: "not-a-date", now: Date()) == .unknown)
}

@Test func recentObservationIsFresh() {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let observedAt = ISO8601DateFormatter().string(from: now.addingTimeInterval(-60))
    #expect(freshness(observedAt: observedAt, now: now) == .fresh)
}

@Test func exactlyAtThresholdIsStale() {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let observedAt = ISO8601DateFormatter().string(from: now.addingTimeInterval(-staleThresholdSeconds))
    #expect(freshness(observedAt: observedAt, now: now) == .stale(ageDisplay: "15m"))
}

@Test func staleThresholdExceedsCheckInPlusOneRefreshCycleAndKeepsCheckInsFresh() {
    let checkInSeconds: TimeInterval = 600
    let refreshCycleSeconds: TimeInterval = 120
    #expect(staleThresholdSeconds > checkInSeconds + refreshCycleSeconds)

    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let atCheckIn = ISO8601DateFormatter().string(from: now.addingTimeInterval(-checkInSeconds))
    let beforeLimit = ISO8601DateFormatter().string(from: now.addingTimeInterval(-(staleThresholdSeconds - 1)))
    #expect(freshness(observedAt: atCheckIn, now: now) == .fresh)
    #expect(freshness(observedAt: beforeLimit, now: now) == .fresh)
}

@Test func staleBucketsMinutesAndHours() {
    let now = Date(timeIntervalSince1970: 1_700_000_000)

    let fifteenMinutesAgo = ISO8601DateFormatter().string(from: now.addingTimeInterval(-15 * 60))
    #expect(freshness(observedAt: fifteenMinutesAgo, now: now) == .stale(ageDisplay: "15m"))

    let twoHoursAgo = ISO8601DateFormatter().string(from: now.addingTimeInterval(-2 * 3600))
    #expect(freshness(observedAt: twoHoursAgo, now: now) == .stale(ageDisplay: "2h"))
}

@Test func fractionalSecondsObservedAtParses() {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let observedAt = formatter.string(from: now.addingTimeInterval(-1200))
    #expect(freshness(observedAt: observedAt, now: now) == .stale(ageDisplay: "20m"))
}
