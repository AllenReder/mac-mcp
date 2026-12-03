import Foundation

/// Parsed common types. Conversion to system objects happens in each domain.

public struct RecurrenceSpec: Sendable, Equatable {
  public enum Freq: String, Sendable { case daily, weekly, monthly, yearly }
  public var freq: Freq
  public var interval: Int = 1
  public var byWeekday: [String] = []
  public var byMonthDay: [Int] = []
  public var byMonth: [Int] = []
  public var bySetPos: [Int] = []
  public var until: DateValue?
  public var count: Int?

  public static let weekdays = ["SU", "MO", "TU", "WE", "TH", "FR", "SA"]

  public static func parse(_ json: JSON, field: String = "recurrence") throws -> RecurrenceSpec {
    guard let o = json.objectValue else { throw ToolError.invalid("\(field) must be an object") }
    let known: Set = ["freq", "interval", "by_weekday", "by_month_day", "by_month", "by_set_pos", "until", "count"]
    if let bad = o.keys.first(where: { !known.contains($0) }) { throw ToolError.invalid("\(field) has unknown field: \(bad)") }
    guard let f = o["freq"]?.stringValue, let freq = Freq(rawValue: f) else {
      throw ToolError.invalid("\(field).freq must be daily, weekly, monthly, or yearly")
    }
    var r = RecurrenceSpec(freq: freq)
    if let i = o["interval"] {
      guard let v = i.intValue, v >= 1 else { throw ToolError.invalid("\(field).interval must be a positive integer") }
      r.interval = v
    }
    func ints(_ k: String) throws -> [Int] {
      guard let v = o[k], !v.isNull else { return [] }
      guard let a = v.arrayValue else { throw ToolError.invalid("\(field).\(k) must be an array of integers") }
      return try a.map {
        guard let n = $0.intValue else { throw ToolError.invalid("\(field).\(k) must be an array of integers") }
        return n
      }
    }
    if let w = o["by_weekday"], !w.isNull {
      guard let a = w.arrayValue?.compactMap({ $0.stringValue }), a.allSatisfy({ weekdays.contains($0) }) else {
        throw ToolError.invalid("\(field).by_weekday values must be MO, TU, WE, TH, FR, SA, or SU")
      }
      r.byWeekday = a
    }
    r.byMonthDay = try ints("by_month_day")
    r.byMonth = try ints("by_month")
    r.bySetPos = try ints("by_set_pos")
    if let u = o["until"], !u.isNull {
      guard let s = u.stringValue, let d = DateCodec.parse(s) else { throw ToolError.invalid("\(field).until is not a valid date") }
      r.until = d
    }
    if let c = o["count"], !c.isNull {
      guard let n = c.intValue, n >= 1 else { throw ToolError.invalid("\(field).count must be a positive integer") }
      r.count = n
    }
    if r.until != nil && r.count != nil { throw ToolError.invalid("\(field) cannot specify both until and count") }
    return r
  }

  public var json: JSON {
    JSON.obj([
      "freq": freq.rawValue,
      "interval": interval,
      "by_weekday": byWeekday.isEmpty ? nil : byWeekday,
      "by_month_day": byMonthDay.isEmpty ? nil : byMonthDay,
      "by_month": byMonth.isEmpty ? nil : byMonth,
      "by_set_pos": bySetPos.isEmpty ? nil : bySetPos,
      "until": until.map { $0.isDateOnly ? DateCodec.formatDay($0.components) as Any : DateCodec.format($0.date) as Any },
      "count": count,
    ])
  }
}

public enum PlaceSpec: Sendable, Equatable {
  case current
  case query(String)
  case coordinate(lat: Double, lon: Double, name: String?)

  public static func parse(_ json: JSON, field: String) throws -> PlaceSpec {
    if json.stringValue == "current" { return .current }
    guard let o = json.objectValue else { throw ToolError.invalid("\(field) must be \"current\", {query}, or {lat, lon}") }
    if let q = o["query"]?.stringValue, !q.isEmpty {
      let extra = o.keys.filter { $0 != "query" }.sorted()
      if !extra.isEmpty { throw ToolError.invalid("\(field) has unknown fields: \(extra.joined(separator: ", "))") }
      return .query(q)
    }
    if let lat = o["lat"]?.doubleValue, let lon = o["lon"]?.doubleValue {
      let extra = o.keys.filter { !["lat", "lon", "name"].contains($0) }.sorted()
      if !extra.isEmpty { throw ToolError.invalid("\(field) has unknown fields: \(extra.joined(separator: ", "))") }
      guard (-90...90).contains(lat), (-180...180).contains(lon) else { throw ToolError.invalid("\(field) coordinates are out of range") }
      return .coordinate(lat: lat, lon: lon, name: o["name"]?.stringValue)
    }
    throw ToolError.invalid("\(field) must be \"current\", {query}, or {lat, lon}")
  }
}

public enum AlarmSpec: Sendable, Equatable {
  case absolute(DateValue)
  case relative(minutesBefore: Double)
  case location(place: PlaceSpec, onArrive: Bool, radiusM: Double?)

  public static func parse(_ json: JSON, field: String = "alarms") throws -> AlarmSpec {
    guard let o = json.objectValue else { throw ToolError.invalid("Elements of \(field) must be objects") }
    let known: Set = ["at", "before_minutes", "place", "on", "radius_m"]
    let extra = o.keys.filter { !known.contains($0) }.sorted()
    if !extra.isEmpty { throw ToolError.invalid("\(field) has unknown fields: \(extra.joined(separator: ", "))") }
    let kinds = ["at", "before_minutes", "place"].filter { o[$0] != nil }
    guard kinds.count == 1 else { throw ToolError.invalid("Each item in \(field) must specify exactly one of at, before_minutes, or place") }
    if let at = o["at"] {
      if o["on"] != nil || o["radius_m"] != nil { throw ToolError.invalid("\(field).on and radius_m are only valid with place") }
      guard let s = at.stringValue, let d = DateCodec.parse(s) else { throw ToolError.invalid("\(field).at is not a valid date") }
      return .absolute(d)
    }
    if let m = o["before_minutes"] {
      if o["on"] != nil || o["radius_m"] != nil { throw ToolError.invalid("\(field).on and radius_m are only valid with place") }
      guard let v = m.doubleValue else { throw ToolError.invalid("\(field).before_minutes must be a number") }
      return .relative(minutesBefore: v)
    }
    let place = try PlaceSpec.parse(o["place"]!, field: "\(field).place")
    guard let on = o["on"]?.stringValue, on == "arrive" || on == "leave" else {
      throw ToolError.invalid("\(field).on must be arrive or leave")
    }
    var radius: Double?
    if let r = o["radius_m"], !r.isNull {
      guard let rv = r.doubleValue else { throw ToolError.invalid("\(field).radius_m must be a number") }
      radius = rv
    }
    return .location(place: place, onArrive: on == "arrive", radiusM: radius)
  }
}

/// Type-prefixed ID in the form "<kind>:<native>".
public enum TypedID {
  public static func make(_ kind: String, _ native: String) -> String { "\(kind):\(native)" }

  /// Extracts the native ID, throwing an error if the prefix does not match.
  public static func native(_ id: String, kind: String) throws -> String {
    let prefix = kind + ":"
    guard id.hasPrefix(prefix), id.count > prefix.count else {
      throw ToolError.invalid("ID must start with \(prefix): \(id)")
    }
    return String(id.dropFirst(prefix.count))
  }
}
