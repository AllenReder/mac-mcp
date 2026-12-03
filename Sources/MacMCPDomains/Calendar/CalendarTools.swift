import EventKit
import Foundation
import MacMCPCore

/// calendar_read / calendar_write / calendar_delete.
/// Lookup, JSON serialization, and field updates live in CalendarEK.swift; pure logic lives in CalendarLogic.swift.
enum CalendarTools {
  static var all: [ToolSpec] { [read, write, delete] }

  // MARK: - Shared parameters

  static let eventID = Param("id", .string, "event:... (entire series if recurring)")
  static let occurrenceID = Param("occurrence_id", .string, "occurrence:... (single occurrence)")
  static let spanParam = Param(
    "span", .enumeration(["this", "future"]), "Recurring: this (occurrence_id) or future")
  static let timeZoneParam = Param("time_zone", .string, "IANA time zone (e.g. America/Los_Angeles)")

  static let eventFieldParams: [Param] = [
    Param("title", .string),
    .dateTime("start"),
    .dateTime("end", "Exclusive end (day after last day if all-day)"),
    Param("calendar_id", .string, "cal:... (default on create; moves on update)"),
    Param("all_day", .boolean, "Inferred true if start/end are date-only"),
    timeZoneParam,
    Param("location", .string, nullable: true),
    Param("notes", .string, nullable: true),
    Param("url", .string, nullable: true),
    .alarms(nullable: true), .recurrence(nullable: true),
    Param("availability", .enumeration(["busy", "free", "tentative"]), "Calendar-dependent"),
  ]
  static let createFields = [
    "calendar_id", "all_day", "time_zone", "location", "notes", "url", "alarms", "recurrence", "availability",
  ]

  // MARK: - calendar_read

  static let read = ToolSpec(
    name: "calendar_read", title: "Read Calendar",
    description: "Recurring events expand on query; get includes attendees/conference links.",
    group: "core", annotation: .R,
    params: [
      Param("account_id", .string, "account:..."),
      .dateTime("start"),
      .dateTime("end", "Exclusive (max 366d)"),
      Param("calendar_ids", .array(.string), "cal:..."),
      Param("query", .string, "Match title/location/notes"),
      .limit, .cursor,
      eventID, occurrenceID,
      Param("duration_minutes", .integer, minimum: 1),
      Param(
        "working_hours",
        .custom(
          schema: [
            "type": "object", "additionalProperties": false, "required": ["start", "end"],
            "properties": [
              "start": ["type": "string", "description": "HH:MM"],
              "end": ["type": "string", "description": "HH:MM (<=24:00)"],
              "weekdays": ["type": "array", "items": Schemas.weekday],
            ],
          ], check: .object),
        "Weekdays default MO-FR"),
      timeZoneParam,
    ],
    actions: [
      ActionSpec("calendars", "List calendars", optional: ["account_id"], effect: .read, permissions: [.calendar]) { args, _ in
        var cals = store.calendars(for: .event)
        if let a = try args.string("account_id") {
          let native = try TypedID.native(a, kind: "account")
          cals = cals.filter { $0.source.sourceIdentifier == native }
        }
        return .items(cals.sorted { ($0.source.title, $0.title) < ($1.source.title, $1.title) }.map(calendarJSON))
      },
      ActionSpec(
        "events", "Query range", required: ["start", "end"],
        optional: ["calendar_ids", "query", "limit", "cursor"], effect: .read, permissions: [.calendar],
        example: #"{"action":"events","start":"2026-12-01","end":"2026-12-08"}"#
      ) { args, _ in
        let start = try args.date("start")!.date
        let end = try args.date("end")!.date
        try CalendarLogic.checkSpan(start: start, end: end)
        let cals = try args.stringArray("calendar_ids").map { try $0.map(calendar) }
        var items = events(start: start, end: end, calendars: cals)
        if let q = try args.string("query")?.lowercased(), !q.isEmpty {
          items = items.filter { e in
            [e.title, e.location, e.notes].contains { ($0 ?? "").lowercased().contains(q) }
          }
        }
        let p = try args.page()
        let (page, next) = Pagination.slice(items, limit: p.limit, offset: p.offset)
        return .items(page.map { eventJSON($0) }, next: next)
      },
      ActionSpec(
        "get", "Event details", required: ["id|occurrence_id"], exclusive: [["id", "occurrence_id"]], effect: .read,
        permissions: [.calendar]
      ) { args, _ in
        let (e, _) = try target(args)
        return .item(eventJSON(e, detail: true))
      },
      ActionSpec(
        "free_slots", "Free slots >= duration_minutes", required: ["start", "end", "duration_minutes"],
        optional: ["calendar_ids", "working_hours", "time_zone"], effect: .read, permissions: [.calendar],
        example:
          #"{"action":"free_slots","start":"2026-12-01","end":"2026-12-06","duration_minutes":60,"working_hours":{"start":"09:00","end":"18:00"}}"#
      ) { args, _ in
        let tz = try args.string("time_zone").map(CalendarLogic.timeZone) ?? .current
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = tz
        func day(_ k: String) throws -> Date {
          let d = try CalendarLogic.parseDate(try args.requiredString(k), key: k, timeZone: tz)
          guard d.isDateOnly else { return d.date }
          // Interpret date-only values as 00:00 in time_zone.
          let local = localCalendar.dateComponents([.year, .month, .day], from: d.date)
          return cal.date(from: local) ?? d.date
        }
        let start = try day("start")
        let end = try day("end")
        try CalendarLogic.checkSpan(start: start, end: end)
        guard let minutes = try args.int("duration_minutes"), minutes >= 1 else {
          throw ToolError.invalid("duration_minutes must be a positive integer")
        }
        let working = try args["working_hours"].flatMap { $0.isNull ? nil : try CalendarLogic.WorkingHours.parse($0) }
        let cals = try args.stringArray("calendar_ids").map { try $0.map(calendar) }
        let busy = events(start: start, end: end, calendars: cals).filter(occupiesTime).map {
          DateInterval(start: $0.startDate, end: max($0.startDate, $0.endDate))
        }
        let slots = CalendarLogic.freeSlots(
          range: DateInterval(start: start, end: end), busy: busy, minDuration: Double(minutes) * 60,
          working: working, calendar: cal)
        return .items(
          slots.map {
            JSON.obj([
              "start": DateCodec.format($0.start, timeZone: tz), "end": DateCodec.format($0.end, timeZone: tz),
              "duration_minutes": Int($0.duration / 60),
            ])
          }, summary: "\(slots.count) free \(slots.count == 1 ? "slot" : "slots")")
      },
    ])

  // MARK: - calendar_write

  /// Changing time or location on an event with attendees sends updates to them, so treat as external communication.
  static let notifyingFields = ["start", "end", "all_day", "time_zone", "location", "recurrence"]

  static let write = ToolSpec(
    name: "calendar_write", title: "Modify Calendar",
    description: "Cannot add attendees; null clears nullable fields; recurring updates require span.",
    group: "core", annotation: .W,
    params: [eventID, occurrenceID, spanParam] + eventFieldParams + [.requestID],
    actions: [
      ActionSpec(
        "create", "Create event", required: ["title", "start", "end"], optional: createFields + ["request_id"],
        effect: .create, permissions: [.calendar],
        example:
          #"{"action":"create","title":"Team meeting","start":"2026-12-03T14:00","end":"2026-12-03T15:00","alarms":[{"before_minutes":10}]}"#
      ) { args, ctx in
        try await ctx.idempotent(args) {
          let e = EKEvent(eventStore: store)
          if !args.has("calendar_id") {
            guard let def = store.defaultCalendarForNewEvents else { throw ToolError.invalid("No default calendar; provide calendar_id") }
            e.calendar = def
          }
          var applied = try await applyFields(args, to: e)
          let (timeApplied, warnings) = try applyTimes(args, to: e, isNew: true)
          applied += timeApplied
          do { try store.save(e, span: .thisEvent, commit: true) } catch {
            throw ToolError.app("Failed to save event", underlying: error)
          }
          let back = e.eventIdentifier.flatMap { store.event(withIdentifier: $0) }
          let verified =
            back?.title == e.title && back.map { CalendarLogic.Occurrence.same($0.startDate, e.startDate) } == true
          return .write(
            eventJSON(back ?? e, detail: true), applied: applied, verified: verified, warnings: warnings,
            summary: "Created event \(describe(e))")
        }
      },
      ActionSpec(
        "update", "Update event", required: ["id|occurrence_id"], optional: ["span", "title", "start", "end"] + createFields,
        exclusive: [["id", "occurrence_id"]], effect: .modify,
        confirm: .when { args, _ in
          let changed = notifyingFields.filter { args.isPresent($0) }
          guard !changed.isEmpty else { return nil }
          let (e, _) = try target(args)
          guard e.hasAttendees, let n = e.attendees?.count, n > 0 else { return nil }
          let who = attendeeEmails(e).prefix(10).joined(separator: ", ")
          return "Update \(changed.joined(separator: ", ")) for event \(describe(e))? The system will notify \(n) \(n == 1 ? "attendee" : "attendees"): \(who)"
        },
        permissions: [.calendar],
        example: #"{"action":"update","occurrence_id":"occurrence:…","span":"this","start":"2026-12-03T16:00"}"#
      ) { args, _ in
        let (e, viaOccurrence) = try target(args)
        let sp = try span(for: e, args: args, viaOccurrence: viaOccurrence)
        if sp == .thisEvent && e.hasRecurrenceRules && args.isPresent("recurrence") {
          throw ToolError.invalid("span: \"this\" cannot modify recurrence rules; use span: \"future\"")
        }
        var applied = try await applyFields(args, to: e)
        let (timeApplied, warnings) = try applyTimes(args, to: e, isNew: false)
        applied += timeApplied
        if applied.isEmpty { throw ToolError.invalid("No fields to update") }
        do { try store.save(e, span: sp, commit: true) } catch { throw ToolError.app("Failed to save event", underlying: error) }
        // Splitting a series may change eventIdentifier; re-fetch using the saved event.
        let back = e.eventIdentifier.flatMap { eid -> EKEvent? in
          let oid = TypedID.make(
            "occurrence", CalendarLogic.Occurrence.encode(eventID: eid, start: e.occurrenceDate ?? e.startDate))
          return try? occurrence(oid)
        }
        let verified = back?.title == e.title && back.map { CalendarLogic.Occurrence.same($0.startDate, e.startDate) } == true
        return .write(
          eventJSON(back ?? e, detail: true), applied: applied, verified: verified, warnings: warnings,
          summary: "Updated event \(describe(e))")
      },
    ])

  // MARK: - calendar_delete

  static let delete = ToolSpec(
    name: "calendar_delete", title: "Delete Calendar Event",
    description: "Delete event permanently (recurring requires span; confirms if attendees exist).",
    group: "core", annotation: .W,
    params: [eventID, occurrenceID, spanParam],
    actions: [
      ActionSpec(
        "", "Delete an event", required: ["id|occurrence_id"], optional: ["span"], exclusive: [["id", "occurrence_id"]],
        effect: .remove, recoverable: false,
        confirm: .when { args, _ in
          let (e, via) = try target(args)
          guard e.hasAttendees, let n = e.attendees?.count, n > 0 else { return nil }
          let scope: String =
            !e.hasRecurrenceRules ? "" : (try? args.string("span")) == "this" ? " (this occurrence only)" : via ? " (this and future occurrences)" : " (entire series)"
          let who = attendeeEmails(e).prefix(10).joined(separator: ", ")
          return "Delete event \(describe(e))\(scope)? This cannot be undone. It has \(n) \(n == 1 ? "attendee" : "attendees"), and the system may send them cancellation notices: \(who)"
        },
        permissions: [.calendar]
      ) { args, _ in
        let (e, via) = try target(args)
        let sp = try span(for: e, args: args, viaOccurrence: via)
        let desc = describe(e)
        let ids = eventJSON(e)
        do { try store.remove(e, span: sp, commit: true) } catch { throw ToolError.app("Failed to delete event", underlying: error) }
        return .receipt(
          JSON.obj([
            "deleted": via ? ids.objectValue?["occurrence_id"] : ids.objectValue?["id"],
            "title": e.title,
            "span": e.hasRecurrenceRules ? (sp == .thisEvent ? "this" : "future") : nil,
          ]), summary: "Deleted event \(desc)")
      },
    ])
}
