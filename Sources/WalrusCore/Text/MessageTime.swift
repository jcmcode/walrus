import Foundation

public enum MessageTime {
  /// "14:05" today, "Dec 24, 14:05" on another day and with the year in another year, in the user's
  /// own format.
  public static func label(
    _ date: Date, now: Date = Date(), calendar: Calendar = .current, locale: Locale = .current
  ) -> String {
    var style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone).hour().minute()
    if !calendar.isDate(date, inSameDayAs: now) {
      style = style.month(.abbreviated).day()
      if !calendar.isDate(date, equalTo: now, toGranularity: .year) { style = style.year() }
    }
    return date.formatted(style)
  }
}
