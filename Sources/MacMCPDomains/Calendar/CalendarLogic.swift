import Foundation
import MacMCPCore

/// Pure EventKit-free logic for Calendar, designed for unit testing.
enum CalendarLogic {
  static let weekdayCodes = ["SU", "MO", "TU", "WE", "TH", "FR", "SA"]
  /// Maximum query and free-slot search span in days.
  static let maxSpanDays = 366

  // MARK: - occurrence_id

  /// Native ID for a single occurrence: "<eventIdentifier>@<original start time in compact UTC>".
  /// Original start comes from EKEvent.occurrenceDate, which stays stable even if rescheduled.
  enum Occurrence {
    static func formatter() -> ISO8601DateFormatter {
      let f = ISO8601DateFormatter()
      f.formatOptions = [.withYear, .withMonth, .withDay, .withTime, .withTimeZone]
      f.timeZone = TimeZone(secondsFromGMT: 0)
      return f
    }

    static func encode(eventID: String, start: Date) -> String {
      let whole = Date(timeIntervalSince1970: floor(start.timeIntervalSince1970))
      return "\(eventID)@\(formatter().string(from: whole))"
    }

    static func decode(_ native: String) throws -> (eventID: String, start: Date) {
      guard let at = native.lastIndex(of: "@") else { throw ToolError.invalid("Invalid occurrence_id format") }
      let eid = String(native[..<at])
      let stamp = String(native[native.index(after: at)...])
      guard !eid.isEmpty, let d = formatter().date(from: stamp) else { throw ToolError.invalid("Invalid occurrence_id format") }
      return (eid, d)
    }

    /// Whether two timestamps represent the same occurrence (compared to whole seconds).
    static func same(_ a: Date, _ b: Date) -> Bool {
      Int64(floor(a.timeIntervalSince1970)) == Int64(floor(b.timeIntervalSince1970))
    }
  }

  // MARK: - Dates

  struct CalDate: Equatable {
    var date: Date
    var isDateOnly: Bool
  }

  /// Parse a date argument. If time_zone is given and the input lacks an offset, interpret it in that time zone.
  static func parseDate(_ s: String, key: String, timeZone: TimeZone?) throws -> CalDate {
    guard let v = DateCodec.parse(s) else { throw ToolError.invalid("\(key) is not a valid ISO 8601 date: \(s)") }
    if v.isDateOnly { return CalDate(date: v.date, isDateOnly: true) }
    let hasOffset = s.trimmingCharacters(in: .whitespaces).wholeMatch(of: #/.*(Z|[+-]\d{2}:?\d{2})/#) != nil
    guard let tz = timeZone, !hasOffset else { return CalDate(date: v.date, isDateOnly: false) }
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = tz
    var c = v.components
    c.nanosecond = nil
    guard let d = cal.date(from: c) else { throw ToolError.invalid("\(key) does not exist in time zone \(tz.identifier): \(s)") }
    return CalDate(date: d, isDateOnly: false)
  }

  static func timeZone(_ name: String) throws -> TimeZone {
    guard let tz = TimeZone(identifier: name) else { throw ToolError.invalid("time_zone is not a valid IANA time zone identifier: \(name)") }
    return tz
  }

  /// Convert an EventKit all-day end date (typically 23:59:59 of the last day) to an exclusive 00:00 end date.
  static func exclusiveAllDayEnd(start: Date, end: Date, calendar cal: Calendar) -> Date {
    let s = cal.startOfDay(for: start)
    let last = cal.startOfDay(for: max(end.addingTimeInterval(-1), s))
    return cal.date(byAdding: .day, value: 1, to: last) ?? end
  }

  /// Event time range with exclusive end; for all-day events, both start and end are local 00:00.
  struct Times: Equatable {
    var start: Date
    var end: Date
    var allDay: Bool
  }

  /// Resolve updated event times from arguments and previous values.
  /// - When all_day is omitted: inferred true if provided start/end are all date-only, otherwise preserved.
  /// - When only start is provided: preserves original duration.
  /// - All-day end is exclusive; if end <= start, treats as a single day with a warning.
  static func resolveTimes(
    old: Times?, start: CalDate?, end: CalDate?, allDay: Bool?, calendar cal: Calendar
  ) throws -> (Times, [String]) {
    var warnings: [String] = []
    let given = [start, end].compactMap { $0 }
    let isAllDay = allDay ?? (given.isEmpty ? (old?.allDay ?? false) : given.allSatisfy { $0.isDateOnly })
    guard var s = start?.date ?? old?.start else { throw ToolError.invalid("Missing start") }
    var e: Date
    if let end {
      e = end.date
    } else if let old {
      e = start == nil ? old.end : s.addingTimeInterval(old.end.timeIntervalSince(old.start))
    } else {
      throw ToolError.invalid("Missing end")
    }
    if isAllDay {
      s = cal.startOfDay(for: s)
      let d = cal.startOfDay(for: e)
      e = d == e ? e : (cal.date(byAdding: .day, value: 1, to: d) ?? e)
      if e <= s {
        e = cal.date(byAdding: .day, value: 1, to: s) ?? s
        warnings.append("All-day event end is exclusive; treated as a single-day event. For multi-day events, set end to the day after the last day.")
      }
    } else if e < s {
      throw ToolError.invalid("end is earlier than start")
    }
    return (Times(start: s, end: e, allDay: isAllDay), warnings)
  }

  /// Validate a query range: end must be after start and span at most 366 days.
  static func checkSpan(start: Date, end: Date) throws {
    guard end > start else { throw ToolError.invalid("end must be later than start") }
    // Allow a 1-hour margin for DST transitions.
    if end.timeIntervalSince(start) > Double(maxSpanDays) * 86400 + 3600 {
      throw ToolError.invalid("Query span cannot exceed \(maxSpanDays) days")
    }
  }

  /// Whether [s, e) overlaps [rs, re). Zero-duration events match if their start falls within the range.
  static func overlaps(start s: Date, end e: Date, rangeStart rs: Date, rangeEnd re: Date) -> Bool {
    if e <= s { return s >= rs && s < re }
    return s < re && e > rs
  }

  // MARK: - Free slots

  struct WorkingHours: Equatable {
    /// Minutes since 00:00 of the day; end may be 24:00.
    var startMinute: Int
    var endMinute: Int
    var weekdays: Set<String>

    static let defaultWeekdays: Set<String> = ["MO", "TU", "WE", "TH", "FR"]

    static func parse(_ json: JSON) throws -> WorkingHours {
      guard let o = json.objectValue else { throw ToolError.invalid("working_hours must be an object") }
      if let bad = o.keys.first(where: { !["start", "end", "weekdays"].contains($0) }) {
        throw ToolError.invalid("Unknown field in working_hours: \(bad)")
      }
      func minute(_ k: String) throws -> Int {
        guard let s = o[k]?.stringValue,
          let m = s.wholeMatch(of: #/(\d{1,2}):(\d{2})/#), let h = Int(m.1), let mm = Int(m.2),
          mm < 60, h < 24 || (h == 24 && mm == 0)
        else { throw ToolError.invalid("working_hours.\(k) must be in \"HH:MM\" format") }
        return h * 60 + mm
      }
      let s = try minute("start")
      let e = try minute("end")
      guard e > s else { throw ToolError.invalid("working_hours.end must be later than start (overnight ranges are not supported)") }
      var days = defaultWeekdays
      if let w = o["weekdays"], !w.isNull {
        guard let a = w.arrayValue?.compactMap({ $0.stringValue }), a.count == w.arrayValue?.count,
          a.allSatisfy({ weekdayCodes.contains($0) })
        else { throw ToolError.invalid("working_hours.weekdays values must be MO, TU, WE, TH, FR, SA, or SU") }
        days = Set(a)
      }
      return WorkingHours(startMinute: s, endMinute: e, weekdays: days)
    }

    /// Working-hour windows for each matching weekday in the range (clamped to the range).
    func windows(in range: DateInterval, calendar cal: Calendar) -> [DateInterval] {
      var out: [DateInterval] = []
      var day = cal.startOfDay(for: range.start)
      while day < range.end {
        guard let next = cal.date(byAdding: .day, value: 1, to: day) else { break }
        let code = CalendarLogic.weekdayCodes[cal.component(.weekday, from: day) - 1]
        if weekdays.contains(code), let ws = at(startMinute, of: day, next: next, cal),
          let we = at(endMinute, of: day, next: next, cal)
        {
          let s = max(ws, range.start)
          let e = min(we, range.end)
          if e > s { out.append(DateInterval(start: s, end: e)) }
        }
        day = next
      }
      return out
    }

    private func at(_ minute: Int, of day: Date, next: Date, _ cal: Calendar) -> Date? {
      if minute >= 24 * 60 { return next }
      return cal.date(bySettingHour: minute / 60, minute: minute % 60, second: 0, of: day)
    }
  }

  /// Free slots: subtract busy intervals from candidate windows (working hours or full range) and keep those >= minDuration.
  static func freeSlots(
    range: DateInterval, busy: [DateInterval], minDuration: TimeInterval, working: WorkingHours?,
    calendar cal: Calendar
  ) -> [DateInterval] {
    let candidates = working?.windows(in: range, calendar: cal) ?? [range]
    // Merge overlapping busy intervals.
    var merged: [DateInterval] = []
    for b in busy.filter({ $0.duration > 0 }).sorted(by: { $0.start < $1.start }) {
      if let last = merged.last, b.start <= last.end {
        merged[merged.count - 1] = DateInterval(start: last.start, end: max(last.end, b.end))
      } else {
        merged.append(b)
      }
    }
    var out: [DateInterval] = []
    for c in candidates {
      var cursor = c.start
      for b in merged where b.end > c.start && b.start < c.end {
        if b.start > cursor { out.append(DateInterval(start: cursor, end: b.start)) }
        cursor = max(cursor, b.end)
        if cursor >= c.end { break }
      }
      if cursor < c.end { out.append(DateInterval(start: cursor, end: c.end)) }
    }
    return out.filter { $0.duration >= minDuration }
  }

  // MARK: - Participants & conference links

  /// Extract a lowercased email address from a mailto: URL.
  static func email(fromURL url: URL?) -> String? {
    guard let url else { return nil }
    let s = url.absoluteString
    guard s.lowercased().hasPrefix("mailto:") else { return nil }
    let raw = String(s.dropFirst("mailto:".count))
    let addr = (raw.removingPercentEncoding ?? raw).split(separator: "?").first.map(String.init) ?? raw
    return addr.isEmpty ? nil : addr.lowercased()
  }

  static let conferenceHosts = [
    "zoom.us", "zoom.com", "meet.google.com", "teams.microsoft.com", "teams.live.com", "webex.com",
    "facetime.apple.com", "chime.aws", "meeting.tencent.com", "voovmeeting.com", "meetings.feishu.cn",
    "vc.feishu.cn", "meeting.dingtalk.com", "gotomeeting.com", "whereby.com", "bluejeans.com",
  ]

  /// Extract video conference links from URL, location, and notes texts.
  static func conferenceLinks(_ texts: [String?]) -> [String] {
    var out: [String] = []
    for t in texts.compactMap({ $0 }) {
      for m in t.matches(of: #/https?://[^\s<>"'()\[\]]+/#) {
        var link = String(m.output)
        while let last = link.last, ".,;:!?".contains(last) { link.removeLast() }
        guard let host = URL(string: link)?.host?.lowercased() else { continue }
        if conferenceHosts.contains(where: { host == $0 || host.hasSuffix("." + $0) }), !out.contains(link) {
          out.append(link)
        }
      }
    }
    return out
  }
}
