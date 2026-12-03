import Foundation
import Testing

@testable import MacMCPCore
@testable import MacMCPDomains

private typealias L = CalendarLogic

private func cal(_ tz: String) -> Calendar {
  var c = Calendar(identifier: .gregorian)
  c.timeZone = TimeZone(identifier: tz)!
  return c
}

private func at(_ s: String) -> Date { DateCodec.parse(s)!.date }

// MARK: - occurrence_id

@Test func occurrenceRoundTrip() throws {
  let start = at("2026-12-03T14:00:00+08:00")
  let native = L.Occurrence.encode(eventID: "ABC-123:DEF@x", start: start.addingTimeInterval(0.7))
  #expect(native == "ABC-123:DEF@x@20261203T060000Z")
  let (eid, d) = try L.Occurrence.decode(native)
  #expect(eid == "ABC-123:DEF@x")
  #expect(d == start)
  #expect(L.Occurrence.same(d, start.addingTimeInterval(0.5)))
  #expect(!L.Occurrence.same(d, start.addingTimeInterval(1)))
  // Round-trip through TypedID
  let id = TypedID.make("occurrence", native)
  #expect(try TypedID.native(id, kind: "occurrence") == native)
}

@Test func occurrenceDecodeRejectsBadInput() {
  #expect(throws: ToolError.self) { try L.Occurrence.decode("no-separator") }
  #expect(throws: ToolError.self) { try L.Occurrence.decode("@20261203T060000Z") }
  #expect(throws: ToolError.self) { try L.Occurrence.decode("abc@2026-12-03") }
}

// MARK: - Dates

@Test func parseDateHonorsTimeZone() throws {
  let ny = TimeZone(identifier: "America/New_York")!
  let a = try L.parseDate("2026-12-03T09:00", key: "start", timeZone: ny)
  #expect(!a.isDateOnly)
  #expect(a.date == at("2026-12-03T14:00:00Z"))
  // Explicit offset ignores time_zone
  let b = try L.parseDate("2026-12-03T09:00+08:00", key: "start", timeZone: ny)
  #expect(b.date == at("2026-12-03T01:00:00Z"))
  let c = try L.parseDate("2026-12-03", key: "start", timeZone: ny)
  #expect(c.isDateOnly)
  #expect(throws: ToolError.self) { try L.parseDate("12/03/2026", key: "start", timeZone: nil) }
  #expect(throws: ToolError.self) { try L.timeZone("Mars/Base") }
}

@Test func exclusiveAllDayEnd() {
  let c = cal("Asia/Shanghai")
  let start = at("2026-12-01T00:00:00+08:00")
  let next = at("2026-12-02T00:00:00+08:00")
  // Normalize both EventKit's 23:59:59 and next-day 00:00 ends to next day
  #expect(L.exclusiveAllDayEnd(start: start, end: at("2026-12-01T23:59:59+08:00"), calendar: c) == next)
  #expect(L.exclusiveAllDayEnd(start: start, end: next, calendar: c) == next)
  #expect(L.exclusiveAllDayEnd(start: start, end: start, calendar: c) == next)
  #expect(
    L.exclusiveAllDayEnd(start: start, end: at("2026-12-03T23:59:59+08:00"), calendar: c)
      == at("2026-12-04T00:00:00+08:00"))
}

@Test func resolveTimesForCreate() throws {
  let c = cal("Asia/Shanghai")
  func d(_ s: String) -> L.CalDate { L.CalDate(date: at(s), isDateOnly: !s.contains("T")) }
  // Date-only -> all-day
  var (t, w) = try L.resolveTimes(
    old: nil, start: L.CalDate(date: at("2026-12-01T00:00:00+08:00"), isDateOnly: true),
    end: L.CalDate(date: at("2026-12-03T00:00:00+08:00"), isDateOnly: true), allDay: nil, calendar: c)
  #expect(t.allDay && w.isEmpty)
  #expect(t.end.timeIntervalSince(t.start) == 2 * 86400)
  // All-day with end == start -> single day with warning
  (t, w) = try L.resolveTimes(
    old: nil, start: L.CalDate(date: at("2026-12-01T00:00:00+08:00"), isDateOnly: true),
    end: L.CalDate(date: at("2026-12-01T00:00:00+08:00"), isDateOnly: true), allDay: nil, calendar: c)
  #expect(t.allDay && t.end == at("2026-12-02T00:00:00+08:00") && w.count == 1)
  // all_day: true with timestamps -> snap to calendar day
  (t, _) = try L.resolveTimes(
    old: nil, start: d("2026-12-01T09:00:00+08:00"), end: d("2026-12-02T10:00:00+08:00"), allDay: true, calendar: c)
  #expect(t.start == at("2026-12-01T00:00:00+08:00") && t.end == at("2026-12-03T00:00:00+08:00"))
  // Timed event
  (t, _) = try L.resolveTimes(
    old: nil, start: d("2026-12-01T09:00:00+08:00"), end: d("2026-12-01T10:00:00+08:00"), allDay: nil, calendar: c)
  #expect(!t.allDay && t.end.timeIntervalSince(t.start) == 3600)
  #expect(throws: ToolError.self) {
    try L.resolveTimes(
      old: nil, start: d("2026-12-01T10:00:00+08:00"), end: d("2026-12-01T09:00:00+08:00"), allDay: nil, calendar: c)
  }
  #expect(throws: ToolError.self) {
    try L.resolveTimes(old: nil, start: d("2026-12-01T10:00:00+08:00"), end: nil, allDay: nil, calendar: c)
  }
}

@Test func resolveTimesForUpdate() throws {
  let c = cal("Asia/Shanghai")
  let old = L.Times(start: at("2026-12-01T09:00:00+08:00"), end: at("2026-12-01T10:30:00+08:00"), allDay: false)
  // Only start updated: preserve duration
  var (t, _) = try L.resolveTimes(
    old: old, start: L.CalDate(date: at("2026-12-02T14:00:00+08:00"), isDateOnly: false), end: nil, allDay: nil,
    calendar: c)
  #expect(t.start == at("2026-12-02T14:00:00+08:00") && t.end == at("2026-12-02T15:30:00+08:00") && !t.allDay)
  // Only end updated
  (t, _) = try L.resolveTimes(
    old: old, start: nil, end: L.CalDate(date: at("2026-12-01T11:00:00+08:00"), isDateOnly: false), allDay: nil,
    calendar: c)
  #expect(t.start == old.start && t.end == at("2026-12-01T11:00:00+08:00"))
  // Nothing provided: keep existing values
  (t, _) = try L.resolveTimes(old: old, start: nil, end: nil, allDay: nil, calendar: c)
  #expect(t == old)
  // Switch to all-day
  (t, _) = try L.resolveTimes(old: old, start: nil, end: nil, allDay: true, calendar: c)
  #expect(t.allDay && t.start == at("2026-12-01T00:00:00+08:00") && t.end == at("2026-12-02T00:00:00+08:00"))
}

@Test func spanAndOverlap() throws {
  let s = at("2026-01-01T00:00:00+08:00")
  try L.checkSpan(start: s, end: s.addingTimeInterval(366 * 86400))
  #expect(throws: ToolError.self) { try L.checkSpan(start: s, end: s.addingTimeInterval(367 * 86400)) }
  #expect(throws: ToolError.self) { try L.checkSpan(start: s, end: s) }
  let e = s.addingTimeInterval(3600)
  #expect(L.overlaps(start: s, end: e, rangeStart: s, rangeEnd: e))
  #expect(!L.overlaps(start: s, end: e, rangeStart: e, rangeEnd: e.addingTimeInterval(60)))  // Ends exactly when range starts
  #expect(!L.overlaps(start: e, end: e.addingTimeInterval(60), rangeStart: s, rangeEnd: e))  // Starts exactly when range ends
  #expect(L.overlaps(start: s, end: s, rangeStart: s, rangeEnd: e))  // Zero-duration event
}

// MARK: - Free Slots

@Test func workingHoursParse() throws {
  let w = try L.WorkingHours.parse(["start": "09:00", "end": "18:30"])
  #expect(w.startMinute == 540 && w.endMinute == 1110 && w.weekdays == L.WorkingHours.defaultWeekdays)
  let w2 = try L.WorkingHours.parse(["start": "0:00", "end": "24:00", "weekdays": ["SA", "SU"]])
  #expect(w2.endMinute == 1440 && w2.weekdays == ["SA", "SU"])
  #expect(throws: ToolError.self) { try L.WorkingHours.parse(["start": "18:00", "end": "09:00"]) }
  #expect(throws: ToolError.self) { try L.WorkingHours.parse(["start": "9", "end": "18:00"]) }
  #expect(throws: ToolError.self) { try L.WorkingHours.parse(["start": "09:00", "end": "24:30"]) }
  #expect(throws: ToolError.self) { try L.WorkingHours.parse(["start": "09:00", "end": "18:00", "weekdays": ["XX"]]) }
  #expect(throws: ToolError.self) { try L.WorkingHours.parse(["start": "09:00", "end": "18:00", "foo": 1]) }
}

@Test func freeSlotsWithinWorkingHours() throws {
  let c = cal("Asia/Shanghai")
  // 2026-12-04 is Friday, 2026-12-05 is Saturday
  let range = DateInterval(start: at("2026-12-04T00:00:00+08:00"), end: at("2026-12-06T00:00:00+08:00"))
  let busy = [
    DateInterval(start: at("2026-12-04T10:00:00+08:00"), end: at("2026-12-04T11:00:00+08:00")),
    DateInterval(start: at("2026-12-04T10:30:00+08:00"), end: at("2026-12-04T12:00:00+08:00")),  // Overlapping
    DateInterval(start: at("2026-12-04T13:00:00+08:00"), end: at("2026-12-04T13:20:00+08:00")),
    DateInterval(start: at("2026-12-04T17:30:00+08:00"), end: at("2026-12-04T19:00:00+08:00")),  // Extends past end of workday
  ]
  let wh = try L.WorkingHours.parse(["start": "09:00", "end": "18:00"])
  let slots = L.freeSlots(range: range, busy: busy, minDuration: 30 * 60, working: wh, calendar: c)
  #expect(
    slots == [
      DateInterval(start: at("2026-12-04T09:00:00+08:00"), end: at("2026-12-04T10:00:00+08:00")),
      DateInterval(start: at("2026-12-04T12:00:00+08:00"), end: at("2026-12-04T13:00:00+08:00")),
      DateInterval(start: at("2026-12-04T13:20:00+08:00"), end: at("2026-12-04T17:30:00+08:00")),
    ])
  // Raising threshold to 90 min leaves only the afternoon slot
  let long = L.freeSlots(range: range, busy: busy, minDuration: 90 * 60, working: wh, calendar: c)
  #expect(long.count == 1 && long[0].start == at("2026-12-04T13:20:00+08:00"))
}

@Test func freeSlotsWithoutWorkingHours() {
  let c = cal("Asia/Shanghai")
  let range = DateInterval(start: at("2026-12-04T08:00:00+08:00"), end: at("2026-12-04T12:00:00+08:00"))
  let busy = [
    DateInterval(start: at("2026-12-04T07:00:00+08:00"), end: at("2026-12-04T09:00:00+08:00")),  // Extends before range start
    DateInterval(start: at("2026-12-04T11:00:00+08:00"), end: at("2026-12-04T11:00:00+08:00")),  // Ignore zero-duration interval
  ]
  let slots = L.freeSlots(range: range, busy: busy, minDuration: 60, working: nil, calendar: c)
  #expect(slots == [DateInterval(start: at("2026-12-04T09:00:00+08:00"), end: range.end)])
  // Fully booked
  let full = L.freeSlots(
    range: range, busy: [DateInterval(start: range.start, end: range.end)], minDuration: 60, working: nil, calendar: c)
  #expect(full.isEmpty)
}

@Test func workingWindowsAcrossDST() throws {
  // 2026-03-08 is DST start (Sunday) in New York; include all weekdays
  let c = cal("America/New_York")
  let wh = try L.WorkingHours.parse(
    ["start": "09:00", "end": "17:00", "weekdays": ["MO", "TU", "WE", "TH", "FR", "SA", "SU"]])
  let range = DateInterval(start: at("2026-03-07T00:00:00-05:00"), end: at("2026-03-10T00:00:00-04:00"))
  let w = wh.windows(in: range, calendar: c)
  #expect(w.count == 3)
  #expect(w.allSatisfy { $0.duration == 8 * 3600 })
  #expect(w[1].start == at("2026-03-08T09:00:00-04:00"))
}

// MARK: - Attendees & Conference Links

@Test func emailsAndConferenceLinks() throws {
  #expect(L.email(fromURL: URL(string: "mailto:Foo%2Bbar@Example.com")) == "foo+bar@example.com")
  #expect(L.email(fromURL: URL(string: "https://x.com")) == nil)
  let links = L.conferenceLinks([
    "https://us02web.zoom.us/j/123?pwd=abc.",
    "会议室 A；备用 https://meet.google.com/abc-defg-hij",
    "资料见 https://example.com/doc 以及 https://us02web.zoom.us/j/123?pwd=abc",
    nil,
  ])
  #expect(links == ["https://us02web.zoom.us/j/123?pwd=abc", "https://meet.google.com/abc-defg-hij"])
}

// MARK: - Registration & Argument Validation

@Test func calendarToolsValidate() throws {
  let reg = ToolRegistry(tools: CalendarTools.all)
  var cfg = Config()
  cfg.tools = ["all"]
  cfg.experimental = true
  let write = try #require(reg.tool(named: "calendar_write"))
  #expect(throws: ToolError.self) {
    try reg.validate(write, ["action": "update", "id": "event:a", "occurrence_id": "occurrence:b"], config: cfg)
  }
  #expect(throws: ToolError.self) { try reg.validate(write, ["action": "update", "span": "this"], config: cfg) }
  #expect(throws: ToolError.self) {
    try reg.validate(write, ["action": "create", "title": "x", "start": "2026-12-01", "end": "2026-12-02", "attendees": ["a@b.c"]], config: cfg)
  }
  _ = try reg.validate(write, ["action": "update", "occurrence_id": "occurrence:b", "span": "this", "title": "y"], config: cfg)
  let del = try #require(reg.tool(named: "calendar_delete"))
  #expect(del.isSingle)
  _ = try reg.validate(del, ["id": "event:a", "span": "future"], config: cfg)
  #expect(throws: ToolError.self) { try reg.validate(del, ["span": "future"], config: cfg) }
  var plain = cfg
  plain.experimental = false
  let read = try #require(reg.tool(named: "calendar_read"))
  #expect(reg.visibleActions(read, config: plain).map(\.name) == ["calendars", "events", "get", "free_slots"])
}
