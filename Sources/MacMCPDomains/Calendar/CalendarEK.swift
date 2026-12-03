import EventKit
import Foundation
import MacMCPCore

/// EventKit lookup, conversion, and field-update helpers for Calendar.
extension CalendarTools {
  static var store: EKEventStore { EK.store }
  static var localCalendar: Calendar {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = .current
    return c
  }

  // MARK: - Lookup

  static func calendar(_ id: String) throws -> EKCalendar {
    let native = try TypedID.native(id, kind: "cal")
    guard let c = store.calendar(withIdentifier: native), c.allowedEntityTypes.contains(.event) else {
      throw ToolError.notFound("calendar \(id)")
    }
    return c
  }

  /// Look up an event by `event:` ID; for recurring events, returns the first occurrence representing the entire series.
  static func event(_ id: String) throws -> EKEvent {
    let native = try TypedID.native(id, kind: "event")
    if let e = store.event(withIdentifier: native) { return e }
    if let e = store.calendarItem(withIdentifier: native) as? EKEvent { return e }
    throw ToolError.notFound("event \(id)")
  }

  /// Look up the specific occurrence identified by an `occurrence:` ID.
  static func occurrence(_ id: String) throws -> EKEvent {
    let native = try TypedID.native(id, kind: "occurrence")
    let (eid, date) = try CalendarLogic.Occurrence.decode(native)
    guard let first = store.event(withIdentifier: eid) else {
      throw ToolError(.staleID, "Event no longer exists or ID is stale: \(id)", fix: "Query again with calendar_read(action: \"events\")")
    }
    if !first.hasRecurrenceRules && !first.isDetached { return first }
    // Rescheduled occurrences may drift from their original date, so search nearby first, then wider.
    for days in [2.0, 400.0] {
      let pred = store.predicateForEvents(
        withStart: date.addingTimeInterval(-days * 86400), end: date.addingTimeInterval(days * 86400),
        calendars: [first.calendar])
      if let e = store.events(matching: pred).first(where: {
        $0.eventIdentifier == eid && CalendarLogic.Occurrence.same($0.occurrenceDate ?? $0.startDate, date)
      }) {
        return e
      }
    }
    throw ToolError(
      .staleID, "Occurrence not found (it may have been deleted or the series was split earlier): \(id)",
      fix: "Query again with calendar_read(action: \"events\")")
  }

  /// Resolve the target event by id or occurrence_id; the Bool indicates whether a single occurrence was specified.
  static func target(_ args: Args) throws -> (EKEvent, Bool) {
    if let o = try args.string("occurrence_id") { return (try occurrence(o), true) }
    return (try event(try args.requiredString("id")), false)
  }

  /// Determine the EKSpan for writes. Recurring events require span; using id (entire series) only allows "future".
  static func span(for e: EKEvent, args: Args, viaOccurrence: Bool) throws -> EKSpan {
    guard e.hasRecurrenceRules || e.isDetached else { return .thisEvent }
    guard let s = try args.string("span") else {
      throw ToolError.invalid(
        "This is a recurring event; span is required: \"this\" affects only this occurrence, \"future\" affects this and future occurrences"
          + (viaOccurrence ? "" : " (the entire series when using id)"))
    }
    if s == "this" && !viaOccurrence {
      throw ToolError.invalid("id refers to the entire series; pass occurrence_id from events to modify a single occurrence, or use span: \"future\" for the entire series")
    }
    return s == "this" ? .thisEvent : .futureEvents
  }

  static func times(of e: EKEvent) -> CalendarLogic.Times {
    if e.isAllDay {
      let cal = localCalendar
      return .init(
        start: cal.startOfDay(for: e.startDate),
        end: CalendarLogic.exclusiveAllDayEnd(start: e.startDate, end: e.endDate, calendar: cal), allDay: true)
    }
    return .init(start: e.startDate, end: e.endDate, allDay: false)
  }

  static func describe(_ e: EKEvent) -> String {
    let t = times(of: e)
    let when =
      t.allDay ? DateCodec.formatDay(t.start) : DateCodec.format(t.start).replacingOccurrences(of: "T", with: " ")
    return "\"\(e.title ?? "Untitled")\" (\(when))"
  }

  // MARK: - JSON

  static func calendarType(_ t: EKCalendarType) -> String {
    switch t {
    case .local: return "local"
    case .calDAV: return "caldav"
    case .exchange: return "exchange"
    case .subscription: return "subscription"
    case .birthday: return "birthday"
    @unknown default: return "unknown"
    }
  }

  static func calendarJSON(_ c: EKCalendar) -> JSON {
    let acct = EK.accountJSON(c.source)
    var avail: [String] = []
    let mask = c.supportedEventAvailabilities
    if mask.contains(.busy) { avail.append("busy") }
    if mask.contains(.free) { avail.append("free") }
    if mask.contains(.tentative) { avail.append("tentative") }
    if mask.contains(.unavailable) { avail.append("unavailable") }
    return JSON.obj([
      "id": TypedID.make("cal", c.calendarIdentifier),
      "title": c.title,
      "account_id": acct.id,
      "account": acct.name,
      "color": EK.hex(c.cgColor),
      "writable": c.allowsContentModifications,
      "type": calendarType(c.type),
      "is_default": c.calendarIdentifier == store.defaultCalendarForNewEvents?.calendarIdentifier,
      "availabilities": avail.isEmpty ? nil : avail,
    ])
  }

  static func availabilityName(_ a: EKEventAvailability) -> String? {
    switch a {
    case .busy: return "busy"
    case .free: return "free"
    case .tentative: return "tentative"
    case .unavailable: return "unavailable"
    default: return nil
    }
  }

  static func statusName(_ s: EKEventStatus) -> String? {
    switch s {
    case .confirmed: return "confirmed"
    case .tentative: return "tentative"
    case .canceled: return "canceled"
    default: return nil
    }
  }

  static func participantJSON(_ p: EKParticipant) -> JSON {
    let status: String =
      switch p.participantStatus {
      case .pending: "pending"
      case .accepted: "accepted"
      case .declined: "declined"
      case .tentative: "tentative"
      case .delegated: "delegated"
      case .completed: "completed"
      case .inProcess: "in_process"
      default: "unknown"
      }
    let role: String =
      switch p.participantRole {
      case .required: "required"
      case .optional: "optional"
      case .chair: "chair"
      case .nonParticipant: "non_participant"
      default: "unknown"
      }
    let type: String =
      switch p.participantType {
      case .person: "person"
      case .room: "room"
      case .resource: "resource"
      case .group: "group"
      default: "unknown"
      }
    return JSON.obj([
      "name": p.name,
      "email": CalendarLogic.email(fromURL: p.url),
      "status": status,
      "role": role,
      "type": type,
      "is_current_user": p.isCurrentUser ? true : nil,
    ])
  }

  static func attendeeEmails(_ e: EKEvent) -> [String] {
    (e.attendees ?? []).compactMap { CalendarLogic.email(fromURL: $0.url) }
  }

  static func eventJSON(_ e: EKEvent, detail: Bool = false) -> JSON {
    let eid = e.eventIdentifier ?? e.calendarItemIdentifier
    let t = times(of: e)
    let start: Any = t.allDay ? DateCodec.formatDay(t.start) : t.start
    let end: Any = t.allDay ? DateCodec.formatDay(t.end) : t.end
    let links = CalendarLogic.conferenceLinks([e.url?.absoluteString, e.location, e.notes])
    let attendees = e.attendees ?? []
    let me = attendees.first { $0.isCurrentUser }
    return JSON.obj([
      "id": TypedID.make("event", eid),
      "occurrence_id": TypedID.make(
        "occurrence", CalendarLogic.Occurrence.encode(eventID: eid, start: e.occurrenceDate ?? e.startDate)),
      "title": e.title,
      "calendar_id": TypedID.make("cal", e.calendar.calendarIdentifier),
      "calendar": e.calendar.title,
      "start": start,
      "end": end,
      "all_day": t.allDay,
      "time_zone": t.allDay ? nil : e.timeZone?.identifier,
      "location": (e.location?.isEmpty ?? true) ? nil : e.location,
      "notes": detail ? e.notes : nil,
      "url": e.url?.absoluteString,
      "availability": availabilityName(e.availability),
      "status": statusName(e.status),
      "recurring": e.hasRecurrenceRules ? true : nil,
      "recurrence": detail ? e.recurrenceRules?.first.map(EK.ruleJSON) : nil,
      "is_detached": e.isDetached ? true : nil,
      "attendee_count": attendees.isEmpty ? nil : attendees.count,
      "my_status": me.map { participantJSON($0).objectValue?["status"] ?? .null },
      "conference_urls": links.isEmpty ? nil : links,
      "alarms": detail && !(e.alarms?.isEmpty ?? true) ? e.alarms!.map(EK.alarmJSON) : nil,
      "organizer": detail ? e.organizer.map(participantJSON) : nil,
      "attendees": detail && !attendees.isEmpty ? attendees.map(participantJSON) : nil,
      "created": detail ? e.creationDate : nil,
      "modified": detail ? e.lastModifiedDate : nil,
      "version": detail ? EK.version(e) : nil,
    ])
  }

  // MARK: - Field updates

  static let timeFields = ["start", "end", "all_day", "time_zone"]

  /// Apply time fields (start, end, all_day, time_zone) and return applied field names and warnings.
  static func applyTimes(_ args: Args, to e: EKEvent, isNew: Bool) throws -> ([String], [String]) {
    let tz = try args.string("time_zone").map(CalendarLogic.timeZone)
    // When updating an existing event, timestamps without an offset default to the event's own time zone.
    let inputZone = tz ?? (isNew || e.isAllDay ? nil : e.timeZone)
    let start = try args.string("start").map { try CalendarLogic.parseDate($0, key: "start", timeZone: inputZone) }
    let end = try args.string("end").map { try CalendarLogic.parseDate($0, key: "end", timeZone: inputZone) }
    let allDay = try args.bool("all_day")
    let touched = timeFields.filter { args.has($0) }
    if touched.isEmpty { return ([], []) }
    let (t, warnings) = try CalendarLogic.resolveTimes(
      old: isNew ? nil : times(of: e), start: start, end: end, allDay: allDay, calendar: localCalendar)
    e.isAllDay = t.allDay
    e.startDate = t.start
    // EventKit all-day event end dates fall within the final day.
    e.endDate = t.allDay ? t.end.addingTimeInterval(-1) : t.end
    if t.allDay {
      e.timeZone = nil
    } else if let tz {
      e.timeZone = tz
    } else if isNew {
      e.timeZone = .current
    }
    return (touched, warnings)
  }

  static func availabilityValue(_ s: String) throws -> EKEventAvailability {
    switch s {
    case "busy": return .busy
    case "free": return .free
    case "tentative": return .tentative
    default: throw ToolError.invalid("availability must be one of: busy, free, tentative")
    }
  }

  /// Apply non-time fields to the event and return the applied field names.
  static func applyFields(_ args: Args, to e: EKEvent) async throws -> [String] {
    var applied: [String] = []
    if let t = try args.string("title") {
      e.title = t
      applied.append("title")
    }
    if let c = try args.string("calendar_id") {
      let cal = try calendar(c)
      guard cal.allowsContentModifications else { throw ToolError.invalid("Calendar \"\(cal.title)\" is read-only") }
      e.calendar = cal
      applied.append("calendar_id")
    }
    if args.isPresent("location") {
      e.location = try args.string("location")
      applied.append("location")
    }
    if args.isPresent("notes") {
      e.notes = try args.string("notes")
      applied.append("notes")
    }
    if args.isPresent("url") {
      if let u = try args.string("url") {
        guard let url = URL(string: u), url.scheme != nil else { throw ToolError.invalid("Invalid url: \(u)") }
        e.url = url
      } else { e.url = nil }
      applied.append("url")
    }
    if args.isPresent("alarms") {
      let a = try args.array("alarms") ?? []
      e.alarms = a.isEmpty ? nil : try await EK.alarms(a)
      applied.append("alarms")
    }
    if args.isPresent("recurrence") {
      if let o = args["recurrence"], !o.isNull {
        e.recurrenceRules = [EK.rule(try RecurrenceSpec.parse(o))]
      } else {
        e.recurrenceRules = nil
      }
      applied.append("recurrence")
    }
    if let a = try args.string("availability") {
      let v = try availabilityValue(a)
      let mask = e.calendar?.supportedEventAvailabilities ?? []
      let ok: Bool =
        switch v {
        case .busy: mask.contains(.busy)
        case .free: mask.contains(.free)
        case .tentative: mask.contains(.tentative)
        default: false
        }
      if !ok && !mask.isEmpty {
        throw ToolError.unsupported("Calendar \"\(e.calendar?.title ?? "")\" does not support availability = \(a)")
      }
      if mask.isEmpty && v != .busy {
        throw ToolError.unsupported("Calendar \"\(e.calendar?.title ?? "")\" does not support setting availability")
      }
      e.availability = v
      applied.append("availability")
    }
    return applied
  }

  // MARK: - Query

  static func events(start: Date, end: Date, calendars: [EKCalendar]?) -> [EKEvent] {
    let pred = store.predicateForEvents(withStart: start, end: end, calendars: calendars)
    return store.events(matching: pred)
      .filter { CalendarLogic.overlaps(start: $0.startDate, end: $0.endDate, rangeStart: start, rangeEnd: end) }
      .sorted { a, b in
        if a.startDate != b.startDate { return a.startDate < b.startDate }
        if a.isAllDay != b.isAllDay { return a.isAllDay }
        return (a.title ?? "") < (b.title ?? "")
      }
  }

  /// Whether an event blocks time: free, all-day, canceled, and declined events do not; tentative events do.
  static func occupiesTime(_ e: EKEvent) -> Bool {
    if e.isAllDay || e.availability == .free || e.status == .canceled { return false }
    if let me = e.attendees?.first(where: { $0.isCurrentUser }), me.participantStatus == .declined { return false }
    return true
  }
}
