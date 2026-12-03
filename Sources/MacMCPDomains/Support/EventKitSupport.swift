import AppKit
import CoreLocation
import EventKit
import Foundation
import MacMCPCore

/// Shared EventKit access and conversion helpers for Reminders and Calendar.
public enum EK {
  nonisolated(unsafe) public static let store = EKEventStore()

  // MARK: - Color

  public static func hex(_ color: CGColor?) -> String? {
    guard let color, let c = NSColor(cgColor: color)?.usingColorSpace(.sRGB) else { return nil }
    return String(
      format: "#%02X%02X%02X", Int(round(c.redComponent * 255)), Int(round(c.greenComponent * 255)),
      Int(round(c.blueComponent * 255)))
  }

  public static func cgColor(hex: String) throws -> CGColor {
    var s = hex.trimmingCharacters(in: .whitespaces)
    if s.hasPrefix("#") { s.removeFirst() }
    guard s.count == 6, let v = UInt32(s, radix: 16) else { throw ToolError.invalid("color must be #RRGGBB: \(hex)") }
    return CGColor(
      srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255,
      alpha: 1)
  }

  // MARK: - Dates

  /// Due-date components: date-only includes year/month/day (all-day); date-time includes hour/minute with time zone.
  public static func components(_ d: DateValue) -> DateComponents {
    var c = DateComponents()
    c.calendar = Calendar(identifier: .gregorian)
    c.year = d.components.year
    c.month = d.components.month
    c.day = d.components.day
    if !d.isDateOnly {
      var cal = Calendar(identifier: .gregorian)
      cal.timeZone = .current
      let local = cal.dateComponents([.year, .month, .day, .hour, .minute], from: d.date)
      c = local
      c.calendar = cal
      c.timeZone = .current
    }
    return c
  }

  /// Format date components for JSON: "YYYY-MM-DD" for all-day, otherwise a timestamp with offset.
  public static func formatComponents(_ c: DateComponents?) -> (String?, Bool) {
    guard let c else { return (nil, false) }
    if c.hour == nil {
      return (DateCodec.formatDay(c), true)
    }
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = c.timeZone ?? .current
    guard let d = cal.date(from: c) else { return (nil, false) }
    return (DateCodec.format(d), false)
  }

  // MARK: - Recurrence

  static let weekdayMap: [String: EKWeekday] = [
    "SU": .sunday, "MO": .monday, "TU": .tuesday, "WE": .wednesday, "TH": .thursday, "FR": .friday, "SA": .saturday,
  ]

  public static func rule(_ r: RecurrenceSpec) -> EKRecurrenceRule {
    let freq: EKRecurrenceFrequency =
      switch r.freq {
      case .daily: .daily
      case .weekly: .weekly
      case .monthly: .monthly
      case .yearly: .yearly
      }
    let days = r.byWeekday.isEmpty ? nil : r.byWeekday.compactMap { weekdayMap[$0].map { EKRecurrenceDayOfWeek($0) } }
    let end: EKRecurrenceEnd? =
      if let c = r.count { EKRecurrenceEnd(occurrenceCount: c) } else if let u = r.until {
        EKRecurrenceEnd(end: u.isDateOnly ? endOfDay(u.date) : u.date)
      } else { nil }
    return EKRecurrenceRule(
      recurrenceWith: freq, interval: r.interval, daysOfTheWeek: days,
      daysOfTheMonth: r.byMonthDay.isEmpty ? nil : r.byMonthDay.map { NSNumber(value: $0) },
      monthsOfTheYear: r.byMonth.isEmpty ? nil : r.byMonth.map { NSNumber(value: $0) },
      weeksOfTheYear: nil, daysOfTheYear: nil,
      setPositions: r.bySetPos.isEmpty ? nil : r.bySetPos.map { NSNumber(value: $0) }, end: end)
  }

  static func endOfDay(_ d: Date) -> Date {
    Calendar.current.date(bySettingHour: 23, minute: 59, second: 59, of: d) ?? d
  }

  public static func ruleJSON(_ rule: EKRecurrenceRule) -> JSON {
    let freq: String =
      switch rule.frequency {
      case .daily: "daily"
      case .weekly: "weekly"
      case .monthly: "monthly"
      case .yearly: "yearly"
      @unknown default: "daily"
      }
    let codes = ["SU", "MO", "TU", "WE", "TH", "FR", "SA"]
    var until: String?
    if let e = rule.recurrenceEnd?.endDate { until = DateCodec.format(e) }
    let count = rule.recurrenceEnd.flatMap { $0.occurrenceCount > 0 ? $0.occurrenceCount : nil }
    return JSON.obj([
      "freq": freq,
      "interval": rule.interval,
      "by_weekday": rule.daysOfTheWeek.map { $0.map { codes[$0.dayOfTheWeek.rawValue - 1] } },
      "by_month_day": rule.daysOfTheMonth.map { $0.map { $0.intValue } },
      "by_month": rule.monthsOfTheYear.map { $0.map { $0.intValue } },
      "by_set_pos": rule.setPositions.map { $0.map { $0.intValue } },
      "until": until,
      "count": count,
    ])
  }

  // MARK: - Alarms

  public static func alarm(_ spec: AlarmSpec) async throws -> EKAlarm {
    switch spec {
    case .absolute(let d):
      return EKAlarm(absoluteDate: d.date)
    case .relative(let m):
      return EKAlarm(relativeOffset: -m * 60)
    case .location(let place, let onArrive, let radius):
      let r = try await Geo.resolve(place)
      let loc = EKStructuredLocation(title: r.name ?? r.address ?? "Location")
      loc.geoLocation = CLLocation(latitude: r.lat, longitude: r.lon)
      loc.radius = radius ?? 100
      let a = EKAlarm()
      a.structuredLocation = loc
      a.proximity = onArrive ? .enter : .leave
      return a
    }
  }

  public static func alarms(_ json: [JSON]) async throws -> [EKAlarm] {
    var out: [EKAlarm] = []
    for (i, j) in json.enumerated() { out.append(try await alarm(try AlarmSpec.parse(j, field: "alarms[\(i)]"))) }
    return out
  }

  public static func alarmJSON(_ a: EKAlarm) -> JSON {
    if let loc = a.structuredLocation, a.proximity != .none {
      return JSON.obj([
        "place": JSON.obj([
          "lat": loc.geoLocation?.coordinate.latitude, "lon": loc.geoLocation?.coordinate.longitude, "name": loc.title,
        ]),
        "on": a.proximity == .enter ? "arrive" : "leave",
        "radius_m": loc.radius > 0 ? loc.radius : nil,
      ])
    }
    if let d = a.absoluteDate { return ["at": .string(DateCodec.format(d))] }
    return ["before_minutes": .number(-a.relativeOffset / 60)]
  }

  // MARK: - Fetch

  public static func fetchReminders(_ predicate: NSPredicate) async -> [EKReminder] {
    await withCheckedContinuation { (c: CheckedContinuation<[EKReminder], Never>) in
      store.fetchReminders(matching: predicate) { c.resume(returning: $0 ?? []) }
    }
  }

  public static func version(_ item: EKCalendarItem) -> String? {
    item.lastModifiedDate.map { String(Int64($0.timeIntervalSince1970 * 1000)) }
  }

  public static func accountJSON(_ source: EKSource?) -> (id: String?, name: String?) {
    guard let source else { return (nil, nil) }
    return (TypedID.make("account", source.sourceIdentifier), source.title)
  }
}
