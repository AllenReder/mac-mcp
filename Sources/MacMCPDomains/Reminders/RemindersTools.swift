import EventKit
import Foundation
import MacMCPCore

/// reminders_read / reminders_write / reminders_delete.
enum RemindersTools {
  static var all: [ToolSpec] { [read, write, delete] }

  static var store: EKEventStore { EK.store }

  // MARK: - Lookup

  static func list(_ id: String) throws -> EKCalendar {
    let native = try TypedID.native(id, kind: "rlist")
    guard let c = store.calendar(withIdentifier: native), c.allowedEntityTypes.contains(.reminder) else {
      throw ToolError.notFound("reminder list \(id)")
    }
    return c
  }

  static func reminder(_ id: String) throws -> EKReminder {
    let native = try TypedID.native(id, kind: "reminder")
    guard let r = store.calendarItem(withIdentifier: native) as? EKReminder else {
      throw ToolError.notFound("reminder \(id)")
    }
    return r
  }

  static func priorityName(_ p: Int) -> String {
    switch p {
    case 1...4: return "high"
    case 5: return "medium"
    case 6...9: return "low"
    default: return "none"
    }
  }

  static func priorityValue(_ s: String) -> Int {
    switch s {
    case "high": return 1
    case "medium": return 5
    case "low": return 9
    default: return 0
    }
  }

  static func dueDate(_ r: EKReminder) -> Date? {
    guard var c = r.dueDateComponents else { return nil }
    if c.calendar == nil { c.calendar = Calendar(identifier: .gregorian) }
    return c.calendar?.date(from: c)
  }

  // MARK: - JSON

  static func listJSON(_ c: EKCalendar) -> JSON {
    let acct = EK.accountJSON(c.source)
    return JSON.obj([
      "id": TypedID.make("rlist", c.calendarIdentifier),
      "title": c.title,
      "color": EK.hex(c.cgColor),
      "account_id": acct.id,
      "account": acct.name,
      "writable": c.allowsContentModifications,
      "is_default": c.calendarIdentifier == store.defaultCalendarForNewReminders()?.calendarIdentifier,
    ])
  }

  static func json(_ r: EKReminder, fields: [String]? = nil) -> JSON {
    let (due, allDay) = EK.formatComponents(r.dueDateComponents)
    let full = JSON.obj([
      "id": TypedID.make("reminder", r.calendarItemIdentifier),
      "title": r.title,
      "list_id": TypedID.make("rlist", r.calendar.calendarIdentifier),
      "list": r.calendar.title,
      "notes": r.notes,
      "url": r.url,
      "completed": r.isCompleted,
      "completed_at": r.completionDate,
      "due": due,
      "all_day": due == nil ? nil : allDay,
      "priority": priorityName(r.priority),
      "alarms": (r.alarms?.isEmpty ?? true) ? nil : r.alarms!.map(EK.alarmJSON),
      "recurrence": r.recurrenceRules?.first.map(EK.ruleJSON),
      "created": r.creationDate,
      "modified": r.lastModifiedDate,
      "version": EK.version(r),
    ])
    guard let fields, case .object(let o) = full else { return full }
    return .object(o.filter { $0.key == "id" || fields.contains($0.key) })
  }

  // MARK: - Field updates

  static let writableFields = ["title", "list_id", "notes", "url", "due", "alarms", "recurrence", "priority"]

  /// Apply present arguments to the reminder and return the applied field names.
  static func apply(_ args: Args, to r: EKReminder) async throws -> [String] {
    var applied: [String] = []
    if let t = try args.string("title") {
      r.title = t
      applied.append("title")
    }
    if let l = try args.string("list_id") {
      r.calendar = try list(l)
      applied.append("list_id")
    }
    if args.isPresent("notes") {
      r.notes = try args.string("notes")
      applied.append("notes")
    }
    if args.isPresent("url") {
      if let u = try args.string("url") {
        guard let url = URL(string: u), url.scheme != nil else { throw ToolError.invalid("Invalid url: \(u)") }
        r.url = url
      } else { r.url = nil }
      applied.append("url")
    }
    if args.isPresent("due") {
      if let d = try args.date("due") { r.dueDateComponents = EK.components(d) } else { r.dueDateComponents = nil }
      applied.append("due")
    }
    if args.isPresent("priority") {
      let p = try args.string("priority") ?? "none"
      guard ["none", "low", "medium", "high"].contains(p) else { throw ToolError.invalid("Invalid priority value: \(p)") }
      r.priority = priorityValue(p)
      applied.append("priority")
    }
    if args.isPresent("alarms") {
      let a = try args.array("alarms") ?? []
      r.alarms = a.isEmpty ? nil : try await EK.alarms(a)
      applied.append("alarms")
    }
    if args.isPresent("recurrence") {
      if let o = args["recurrence"], !o.isNull {
        let spec = try RecurrenceSpec.parse(o)
        guard r.dueDateComponents != nil else { throw ToolError.invalid("Recurring reminders require a due date") }
        r.recurrenceRules = [EK.rule(spec)]
      } else { r.recurrenceRules = nil }
      applied.append("recurrence")
    }
    return applied
  }

  // MARK: - reminders_read

  static let reminderFields = [
    "id", "title", "list_id", "list", "notes", "url", "completed", "completed_at", "due", "all_day",
    "priority", "alarms", "recurrence", "created", "modified", "version",
  ]

  static let read = ToolSpec(
    name: "reminders_read", title: "Read Reminders",
    description: "Read Reminders.",
    group: "core", annotation: .R,
    params: [
      Param("account_id", .string, "account:..."),
      Param("query", .string, "Match title/notes"),
      Param("list_ids", .array(.string), "rlist:..."),
      Param("status", .enumeration(["incomplete", "completed", "all"]), "Default incomplete"),
      .range("due_range", "[start, end)"),
      .range("completed_range", "[start, end)"),
      Param("priority", .enumeration(["none", "low", "medium", "high"])),
      .ids("reminder:..."), .fields(reminderFields), .limit, .cursor,
    ],
    actions: [
      ActionSpec(
        "lists", "List reminder lists", optional: ["account_id"], effect: .read, permissions: [.reminders]
      ) { args, _ in
        var cals = store.calendars(for: .reminder)
        if let a = try args.string("account_id") {
          let native = try TypedID.native(a, kind: "account")
          cals = cals.filter { $0.source.sourceIdentifier == native }
        }
        return .items(cals.sorted { $0.title < $1.title }.map(listJSON))
      },
      ActionSpec(
        "search", "Search reminders",
        optional: ["query", "list_ids", "status", "due_range", "completed_range", "priority", "limit", "cursor"],
        effect: .read, permissions: [.reminders],
        example: #"{"action":"search","status":"incomplete","due_range":{"end":"2026-12-08"}}"#
      ) { args, _ in
        let cals = try args.stringArray("list_ids").map { try $0.map(list) }
        let status = try args.string("status") ?? "incomplete"
        let due = try args.range("due_range")
        let done = try args.range("completed_range")
        let predicate: NSPredicate =
          switch status {
          case "incomplete":
            store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: cals)
          case "completed":
            store.predicateForCompletedReminders(
              withCompletionDateStarting: done?.start?.date, ending: done?.end?.date, calendars: cals)
          default:
            store.predicateForReminders(in: cals)
          }
        var items = await EK.fetchReminders(predicate)
        let q = try args.string("query")?.lowercased()
        let prio = try args.string("priority")
        func inRange(_ d: Date?, _ r: (start: DateValue?, end: DateValue?)?) -> Bool {
          guard let r else { return true }
          guard let d else { return false }
          if let s = r.start, d < s.date { return false }
          if let e = r.end, d >= e.date { return false }
          return true
        }
        items = items.filter { r in
          if let q, !(r.title ?? "").lowercased().contains(q), !(r.notes ?? "").lowercased().contains(q) { return false }
          if let prio, priorityName(r.priority) != prio { return false }
          if !inRange(dueDate(r), due) { return false }
          if status == "all", !inRange(r.completionDate, done) { return false }
          return true
        }
        items.sort { a, b in
          if status == "completed" { return (a.completionDate ?? .distantPast) > (b.completionDate ?? .distantPast) }
          let da = dueDate(a) ?? .distantFuture
          let db = dueDate(b) ?? .distantFuture
          if da != db { return da < db }
          return (a.creationDate ?? .distantPast) < (b.creationDate ?? .distantPast)
        }
        let p = try args.page()
        let (page, next) = Pagination.slice(items, limit: p.limit, offset: p.offset)
        return .items(page.map { json($0) }, next: next)
      },
      ActionSpec("get", "Get details", required: ["ids"], optional: ["fields"], effect: .read, permissions: [.reminders]) {
        args, _ in
        let fields = try args.stringArray("fields")
        let results = try args.ids().map { id -> BatchResult in
          do { return .success(id, item: json(try reminder(id), fields: fields)) } catch { return .failure(id, error) }
        }
        return .results(results)
      },
    ])

  // MARK: - reminders_write

  static let write = ToolSpec(
    name: "reminders_write", title: "Modify Reminders",
    description: "Omitted fields stay unchanged; null clears nullable fields.",
    group: "core", annotation: .W,
    params: [
      .id("reminder:..."), .ids("reminder:..."),
      Param("title", .string),
      Param("list_id", .string, "rlist:... (default on create; moves on update)"),
      Param("notes", .string, nullable: true),
      Param("url", .string, nullable: true),
      .dateTime("due", "", nullable: true),
      .alarms(nullable: true), .recurrence(nullable: true),
      Param("priority", .enumeration(["none", "low", "medium", "high"]), nullable: true),
      Param("completed", .boolean, "Default true; false uncompletes"),
      Param("account_id", .string, "account:..."),
      Param("color", .string, "#RRGGBB"),
      .requestID, .ifVersion,
    ],
    actions: [
      ActionSpec(
        "create", "Create reminder", required: ["title"],
        optional: ["list_id", "notes", "url", "due", "alarms", "recurrence", "priority", "request_id"],
        effect: .create, permissions: [.reminders],
        example: #"{"action":"create","title":"Submit report","due":"2026-12-05T17:00","alarms":[{"before_minutes":30}]}"#
      ) { args, ctx in
        try await ctx.idempotent(args) {
          let r = EKReminder(eventStore: store)
          if !args.has("list_id") {
            guard let def = store.defaultCalendarForNewReminders() else { throw ToolError.invalid("No default reminder list; provide list_id") }
            r.calendar = def
          }
          let applied = try await apply(args, to: r)
          do { try store.save(r, commit: true) } catch { throw ToolError.app("Failed to save reminder", underlying: error) }
          let back = store.calendarItem(withIdentifier: r.calendarItemIdentifier) as? EKReminder
          let verified = back?.title == r.title && back?.calendar.calendarIdentifier == r.calendar.calendarIdentifier
          return .write(json(back ?? r), applied: applied, verified: verified, summary: "Created reminder \"\(r.title ?? "")\"")
        }
      },
      ActionSpec(
        "update", "Update reminder", required: ["id"],
        optional: ["title", "list_id", "notes", "url", "due", "alarms", "recurrence", "priority", "if_version"],
        effect: .modify, permissions: [.reminders]
      ) { args, _ in
        let r = try reminder(try args.requiredString("id"))
        if let v = try args.string("if_version"), v != EK.version(r) {
          throw ToolError(.conflict, "Reminder was modified (current version: \(EK.version(r) ?? "?"))", fix: "Read the reminder again before updating")
        }
        let applied = try await apply(args, to: r)
        if applied.isEmpty { throw ToolError.invalid("No fields to update") }
        do { try store.save(r, commit: true) } catch { throw ToolError.app("Failed to save reminder", underlying: error) }
        store.refreshSourcesIfNecessary()
        let back = store.calendarItem(withIdentifier: r.calendarItemIdentifier) as? EKReminder
        return .write(json(back ?? r), applied: applied, verified: back != nil, summary: "Updated reminder \"\(r.title ?? "")\"")
      },
      ActionSpec(
        "complete", "Set completion", required: ["ids"], optional: ["completed"], effect: .modify,
        permissions: [.reminders]
      ) { args, _ in
        let done = try args.bool("completed") ?? true
        let results = try args.ids().map { id -> BatchResult in
          do {
            let r = try reminder(id)
            r.isCompleted = done
            try store.save(r, commit: true)
            return .success(id, item: json(r, fields: ["title", "completed", "completed_at"]))
          } catch { return .failure(id, error) }
        }
        return .results(results)
      },
      ActionSpec(
        "list_create", "Create list", required: ["title"], optional: ["account_id", "color"], effect: .create,
        permissions: [.reminders]
      ) { args, _ in
        let c = EKCalendar(for: .reminder, eventStore: store)
        c.title = try args.requiredString("title")
        if let a = try args.string("account_id") {
          let native = try TypedID.native(a, kind: "account")
          guard let s = store.sources.first(where: { $0.sourceIdentifier == native }) else {
            throw ToolError.notFound("account \(a)")
          }
          c.source = s
        } else {
          guard let s = store.defaultCalendarForNewReminders()?.source else { throw ToolError.invalid("Provide account_id") }
          c.source = s
        }
        if let color = try args.string("color") { c.cgColor = try EK.cgColor(hex: color) }
        do { try store.saveCalendar(c, commit: true) } catch { throw ToolError.app("Failed to create reminder list", underlying: error) }
        return .write(listJSON(c), applied: args.raw.keys.filter { $0 != "action" }, verified: store.calendar(withIdentifier: c.calendarIdentifier) != nil)
      },
      ActionSpec(
        "list_update", "Update list", required: ["list_id"], optional: ["title", "color"], effect: .modify,
        permissions: [.reminders]
      ) { args, _ in
        let c = try list(try args.requiredString("list_id"))
        var applied: [String] = []
        if let t = try args.string("title") { c.title = t; applied.append("title") }
        if let color = try args.string("color") { c.cgColor = try EK.cgColor(hex: color); applied.append("color") }
        if applied.isEmpty { throw ToolError.invalid("No fields to update") }
        do { try store.saveCalendar(c, commit: true) } catch { throw ToolError.app("Failed to update reminder list", underlying: error) }
        return .write(listJSON(c), applied: applied, verified: true)
      },
    ])

  // MARK: - reminders_delete

  static let delete = ToolSpec(
    name: "reminders_delete", title: "Delete Reminders",
    description: "Delete reminders or list permanently (confirms when >1 item or list).",
    group: "core", annotation: .W,
    params: [.ids("reminder:..."), Param("list_id", .string, "rlist:...")],
    actions: [
      ActionSpec(
        "items", "Delete reminders", required: ["ids"], effect: .remove, recoverable: false,
        confirm: .when { args, _ in
          let ids = try args.ids()
          guard ids.count > 1 else { return nil }
          let titles = ids.compactMap { try? reminder($0).title }.prefix(10).map { "• \($0)" }
          return "Delete \(ids.count) reminders? This cannot be undone:\n" + titles.joined(separator: "\n")
        },
        permissions: [.reminders]
      ) { args, _ in
        let results = try args.ids().map { id -> BatchResult in
          do {
            let r = try reminder(id)
            try store.remove(r, commit: true)
            return .success(id)
          } catch { return .failure(id, error) }
        }
        return .results(results)
      },
      ActionSpec(
        "list", "Delete list", required: ["list_id"], effect: .remove, recoverable: false,
        confirm: .when { args, _ in
          let c = try list(try args.requiredString("list_id"))
          let n = await EK.fetchReminders(store.predicateForReminders(in: [c])).count
          return "Delete reminder list \"\(c.title)\" and its \(n) \(n == 1 ? "reminder" : "reminders")? This cannot be undone."
        },
        permissions: [.reminders]
      ) { args, _ in
        let c = try list(try args.requiredString("list_id"))
        do { try store.removeCalendar(c, commit: true) } catch { throw ToolError.app("Failed to delete reminder list", underlying: error) }
        return .receipt(["deleted": .string(TypedID.make("rlist", c.calendarIdentifier)), "title": .string(c.title)])
      },
    ])
}
