import Foundation

/// The time and the calendar the words of a card are written against, so a
/// test can fix them.
struct ResetClock: Sendable {
    var now: @Sendable () -> Date
    var calendar: Calendar
    var locale: Locale

    static let system = ResetClock(now: { Date() }, calendar: .current, locale: .current)
}

/// A reset time as the Mac's short time, with the weekday when it is not today
/// (HM-42). A day more than six days away, or one already past, gets its date
/// instead, because a weekday name would be taken for the next one.
enum ResetTime {
    static func text(for date: Date, clock: ResetClock) -> String {
        let time = date.formatted(
            Date.FormatStyle(
                date: .omitted, time: .shortened, locale: clock.locale, calendar: clock.calendar,
                timeZone: clock.calendar.timeZone))
        return formatted(date: date, time: time, wideWeekday: true, clock: clock)
    }

    /// Compact reset label for high-density metric columns (e.g. `Thu 11 PM` or `4:15 PM`).
    static func compactText(for date: Date, clock: ResetClock) -> String {
        let time = compactTime(for: date, clock: clock)
        return formatted(date: date, time: time, wideWeekday: false, clock: clock)
    }

    private static func compactTime(for date: Date, clock: ResetClock) -> String {
        let base = Date.FormatStyle(locale: clock.locale, calendar: clock.calendar, timeZone: clock.calendar.timeZone)
        let usesAMPM = DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: clock.locale)?.contains("a") == true
        if usesAMPM, clock.calendar.component(.minute, from: date) == 0 {
            return date.formatted(base.hour(.defaultDigits(amPM: .abbreviated)))
        }
        return date.formatted(
            Date.FormatStyle(
                date: .omitted, time: .shortened, locale: clock.locale, calendar: clock.calendar,
                timeZone: clock.calendar.timeZone))
    }

    private static func formatted(date: Date, time: String, wideWeekday: Bool, clock: ResetClock) -> String {
        let calendar = clock.calendar
        let now = clock.now()
        let base = Date.FormatStyle(locale: clock.locale, calendar: calendar, timeZone: calendar.timeZone)
        if calendar.isDate(date, inSameDayAs: now) { return time }
        let days = calendar.dateComponents(
            [.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: date)
        ).day ?? 0
        if (1...6).contains(days) {
            let weekday = date.formatted(base.weekday(wideWeekday ? .wide : .abbreviated))
            return "\(weekday) \(time)"
        }
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
        let day = date.formatted(sameYear ? base.month(.abbreviated).day() : base.month(.abbreviated).day().year())
        return "\(day), \(time)"
    }
}
