import Foundation

/// Parsed date argument.
public struct DateValue: Sendable, Equatable {
  /// Resolved instant; date-only values use 00:00 local time on that day.
  public let date: Date
  /// True when only a calendar date ("2026-12-01") was given, representing an all-day value.
  public let isDateOnly: Bool
  /// Year, month, and day; date-time values also include hour, minute, and second.
  public let components: DateComponents
  /// Explicit time zone from input offset or Z, or the local time zone if omitted.
  public let timeZone: TimeZone
  /// True if the input included an explicit offset or Z.
  public let hasOffset: Bool

  public init(date: Date, isDateOnly: Bool, components: DateComponents, timeZone: TimeZone, hasOffset: Bool = false) {
    self.date = date
    self.isDateOnly = isDateOnly
    self.components = components
    self.timeZone = timeZone
    self.hasOffset = hasOffset
  }
}

public enum DateCodec {
  /// Formats as ISO 8601 with offset in the given time zone (defaults to local), e.g. 2026-12-01T09:00:00+08:00.
  public static func format(_ date: Date, timeZone: TimeZone = .current) -> String {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime]
    f.timeZone = timeZone
    return f.string(from: date)
  }

  /// Formats as a date-only string: 2026-12-01.
  public static func formatDay(_ components: DateComponents) -> String? {
    guard let y = components.year, let m = components.month, let d = components.day else { return nil }
    return String(format: "%04d-%02d-%02d", y, m, d)
  }

  public static func formatDay(_ date: Date, timeZone: TimeZone = .current) -> String {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = timeZone
    return formatDay(cal.dateComponents([.year, .month, .day], from: date)) ?? ""
  }

  /// Parses "YYYY-MM-DD" or "YYYY-MM-DDTHH:MM[:SS[.fff]]", with optional "Z" or "±HH:MM".
  public static func parse(_ text: String) -> DateValue? {
    let s = text.trimmingCharacters(in: .whitespaces)
    let dateOnly = #/^(\d{4})-(\d{2})-(\d{2})$/#
    if let m = s.wholeMatch(of: dateOnly) {
      var c = DateComponents()
      c.year = Int(m.1); c.month = Int(m.2); c.day = Int(m.3)
      var cal = Calendar(identifier: .gregorian)
      cal.timeZone = .current
      guard let d = cal.date(from: c), validDay(c, cal: cal) else { return nil }
      return DateValue(date: d, isDateOnly: true, components: c, timeZone: .current)
    }
    let full = #/^(\d{4})-(\d{2})-(\d{2})[T ](\d{2}):(\d{2})(?::(\d{2})(?:\.(\d+))?)?(Z|[+-]\d{2}:?\d{2})?$/#
    guard let m = s.wholeMatch(of: full) else { return nil }
    var tz = TimeZone.current
    if let off = m.8 {
      let o = String(off)
      if o == "Z" {
        tz = TimeZone(secondsFromGMT: 0)!
      } else {
        let sign = o.hasPrefix("-") ? -1 : 1
        let digits = o.dropFirst().replacingOccurrences(of: ":", with: "")
        guard digits.count == 4, let hh = Int(digits.prefix(2)), let mm = Int(digits.suffix(2)) else { return nil }
        guard let z = TimeZone(secondsFromGMT: sign * (hh * 3600 + mm * 60)) else { return nil }
        tz = z
      }
    }
    var c = DateComponents()
    c.year = Int(m.1); c.month = Int(m.2); c.day = Int(m.3)
    c.hour = Int(m.4); c.minute = Int(m.5); c.second = m.6.flatMap { Int($0) } ?? 0
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = tz
    guard let hour = c.hour, hour < 24, let minute = c.minute, minute < 60, (c.second ?? 0) < 61 else { return nil }
    guard validDay(c, cal: cal), var d = cal.date(from: c) else { return nil }
    if let frac = m.7, let v = Double("0." + frac) { d = d.addingTimeInterval(v) }
    return DateValue(date: d, isDateOnly: false, components: c, timeZone: tz, hasOffset: m.8 != nil)
  }

  private static func validDay(_ c: DateComponents, cal: Calendar) -> Bool {
    guard let d = cal.date(from: c) else { return false }
    let back = cal.dateComponents([.year, .month, .day], from: d)
    return back.year == c.year && back.month == c.month && back.day == c.day
  }
}
