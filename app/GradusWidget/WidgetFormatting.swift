import Foundation
import GradusKit

enum WidgetFormatting {
    static func percent(_ percentLeft: Double?) -> String {
        percentDisplay(percentLeft)
    }

    /// First provider in ranked order that actually has a displayable reading.
    static func primaryProvider(in snapshot: WidgetSnapshot) -> WidgetProviderSnapshot? {
        snapshot.providers.first { $0.status != .error && $0.selectedWindow != nil }
    }

    static func resetPassed(
        _ window: WidgetWindowSnapshot,
        now: Date
    ) -> Bool {
        resetHasPassed(resetDate: window.resetDate, now: now)
    }

    static func updatedReferenceDate(
        provider: WidgetProviderSnapshot?,
        phoneSyncDate: Date
    ) -> Date {
        provider?.observationDate ?? phoneSyncDate
    }

    static func reset(
        _ resetDate: Date?,
        locale: Locale = Locale(identifier: "en_US_POSIX"),
        timeZone: TimeZone = .current,
        calendar: Calendar = .current
    ) -> String? {
        guard let resetDate else { return nil }
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.calendar = calendar
        formatter.setLocalizedDateFormatFromTemplate("MMMdjm")
        return "resets \(formatter.string(from: resetDate))"
    }

    static func accessibilityLabel(
        snapshot: WidgetSnapshot,
        now: Date? = nil,
        locale: Locale = Locale(identifier: "en_US_POSIX"),
        timeZone: TimeZone = .current,
        calendar: Calendar = .current
    ) -> String {
        guard let provider = primaryProvider(in: snapshot) ?? snapshot.providers.first else {
            return "Usage unavailable"
        }
        return accessibilityLabel(
            provider: provider,
            now: now,
            locale: locale,
            timeZone: timeZone,
            calendar: calendar
        )
    }

    static func accessibilityLabel(
        provider: WidgetProviderSnapshot,
        now: Date? = nil,
        locale: Locale = Locale(identifier: "en_US_POSIX"),
        timeZone: TimeZone = .current,
        calendar: Calendar = .current
    ) -> String {
        guard provider.status != .error, let window = provider.selectedWindow else {
            return "\(provider.providerDisplayName), usage unavailable"
        }
        if let now, resetPassed(window, now: now) {
            return "\(provider.providerDisplayName), \(window.label), \(resetPassedMessage)"
        }
        var parts = [
            provider.providerDisplayName,
            window.label,
            percentDisplay(window.percentLeft, suffix: " percent remaining")
        ]
        if let reset = reset(window.resetDate, locale: locale, timeZone: timeZone, calendar: calendar) {
            parts.append(reset)
        }
        return parts.joined(separator: ", ")
    }
}
