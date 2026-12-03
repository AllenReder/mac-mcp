import Contacts
import Foundation
import MacMCPCore
import Security

/// contacts_read / contacts_write / contacts_delete.
enum ContactsTools {
  static var all: [ToolSpec] { [read, write, delete] }

  nonisolated(unsafe) static let store = CNContactStore()

  // MARK: - Note availability

  static let noteEntitlement = "com.apple.developer.contacts.notes"

  /// Whether the process holds the entitlement required for contact notes.
  static let noteEntitled: Bool = {
    guard let task = SecTaskCreateFromSelf(nil) else { return false }
    let v = SecTaskCopyValueForEntitlement(task, noteEntitlement as CFString, nil)
    return (v as? Bool) == true
  }()

  /// Whether notes can be read/written. Checks the entitlement directly without probing: without it,
  /// fetching note may silently return empty or throw an ObjC exception (CNPropertyNotFetchedException) on access, neither of which can be reported reliably.
  static func noteAvailable() -> Bool { noteEntitled }

  static let noteWarning = "note unavailable: reading contact notes requires the \(noteEntitlement) entitlement, which this process lacks; omitted note."

  // MARK: - Lookup

  static func contactID(_ c: CNContact) -> String { TypedID.make("contact", c.identifier) }

  /// Fetch a contact by ID; when `allowMe` is true, accepts "me" for My Card.
  static func contact(_ id: String, keys: [CNKeyDescriptor], allowMe: Bool = false) throws -> CNContact {
    if id == "me" {
      guard allowMe else { throw ToolError.invalid("\"me\" is not accepted here; provide a contact: ID") }
      do { return try store.unifiedMeContactWithKeys(toFetch: keys) } catch {
        throw ToolError(.notFound, "No \"My Card\" is configured", fix: "In Contacts, select your card and choose Card > Make This My Card")
      }
    }
    let native = try TypedID.native(id, kind: "contact")
    do { return try store.unifiedContact(withIdentifier: native, keysToFetch: keys) } catch {
      let ns = error as NSError
      if ns.domain == CNErrorDomain, ns.code == CNError.recordDoesNotExist.rawValue { throw ToolError.notFound("contact \(id)") }
      throw ToolError.app("Failed to read contact", underlying: error)
    }
  }

  static func group(_ id: String) throws -> CNGroup {
    let native = try TypedID.native(id, kind: "cgroup")
    let gs: [CNGroup]
    do { gs = try store.groups(matching: CNGroup.predicateForGroups(withIdentifiers: [native])) } catch {
      throw ToolError.app("Failed to read contact group", underlying: error)
    }
    guard let g = gs.first else { throw ToolError.notFound("contact group \(id)") }
    return g
  }

  static func members(_ g: CNGroup) throws -> [CNContact] {
    try store.unifiedContacts(
      matching: CNContact.predicateForContactsInGroup(withIdentifier: g.identifier),
      keysToFetch: [CNContactIdentifierKey as CNKeyDescriptor])
  }

  static func groupJSON(_ g: CNGroup) -> JSON {
    JSON.obj([
      "id": TypedID.make("cgroup", g.identifier),
      "name": g.name,
      "count": (try? members(g).count),
    ])
  }

  /// Saving a contact that has a note without the note entitlement fails with NSCocoaErrorDomain 134092 even if the note was not modified.
  static let noteSaveErrorCode = 134092

  static func save(_ req: CNSaveRequest, _ what: String) throws {
    do { try store.execute(req) } catch {
      let ns = error as NSError
      if ns.domain == NSCocoaErrorDomain, ns.code == noteSaveErrorCode, !noteEntitled {
        throw ToolError.unsupported(
          "Failed to \(what): this contact may have a note, and macOS does not allow processes without the \(noteEntitlement) entitlement to modify or delete it",
          details: [
            "underlying": .string("\(ns.domain) \(ns.code)"),
            "backend": "Contacts.framework",
            "alternative": "Edit manually in the Contacts app, or via Contacts AppleScript (not yet integrated)",
          ])
      }
      throw ToolError.app("Failed to \(what)", underlying: error)
    }
  }

  // MARK: - contacts_read

  static let read = ToolSpec(
    name: "contacts_read", title: "Read Contacts",
    description: "ids may include \"me\" (My Card). note requires special entitlement (omitted by default).",
    group: "core", annotation: .R,
    params: [
      Param("query", .string, "Match name/org/email/phone digits"),
      Param("group_id", .string, "cgroup:..."),
      .fields(ContactsModel.allFields, "Default: brief (search) or all except note (get)"),
      .ids("contact:... or \"me\""),
      .limit, .cursor,
    ],
    actions: [
      ActionSpec(
        "search", "Search contacts", optional: ["query", "group_id", "fields", "limit", "cursor"], effect: .read,
        permissions: [.contacts], example: #"{"action":"search","query":"Smith"}"#
      ) { args, _ in
        let fields = try args.stringArray("fields")
        if let fields { try ContactsModel.checkFields(fields) }
        var warnings: [String] = []
        var wanted = fields ?? []
        if wanted.contains("note"), !noteAvailable() {
          wanted.removeAll { $0 == "note" }
          warnings.append(noteWarning)
        }
        let req = CNContactFetchRequest(keysToFetch: ContactsModel.searchKeys + ContactsModel.keys(for: wanted))
        req.sortOrder = .userDefault
        if let g = try args.string("group_id") {
          req.predicate = CNContact.predicateForContactsInGroup(withIdentifier: try group(g).identifier)
        }
        let q = try args.string("query")
        var found: [CNContact] = []
        do {
          try store.enumerateContacts(with: req) { c, _ in
            if let q, !ContactsModel.matches(c, query: q) { return }
            found.append(c)
          }
        } catch { throw ToolError.app("Failed to read contacts", underlying: error) }
        let p = try args.page()
        let (page, next) = Pagination.slice(found, limit: p.limit, offset: p.offset)
        let items = page.map { c in
          fields == nil ? ContactsModel.brief(c, id: contactID(c)) : ContactsModel.json(c, id: contactID(c), fields: wanted)
        }
        return .items(items, next: next, warnings: warnings)
      },
      ActionSpec(
        "get", "Contact details", required: ["ids"], optional: ["fields"], effect: .read, permissions: [.contacts],
        example: #"{"action":"get","ids":["me"]}"#
      ) { args, _ in
        let fields = try args.stringArray("fields")
        if let fields { try ContactsModel.checkFields(fields) }
        var wanted = fields ?? ContactsModel.defaultGetFields
        var warnings: [String] = []
        if wanted.contains("note"), !noteAvailable() {
          wanted.removeAll { $0 == "note" }
          warnings.append(noteWarning)
        }
        let keys = ContactsModel.keys(for: wanted)
        let results = try args.ids().map { id -> BatchResult in
          do {
            let c = try contact(id, keys: keys, allowMe: true)
            return .success(id, item: ContactsModel.json(c, id: contactID(c), fields: wanted))
          } catch { return .failure(id, error) }
        }
        var r = ToolResult.results(results)
        if !warnings.isEmpty, case .object(var o) = r.structured {
          o["warnings"] = .array(warnings.map { .string($0) })
          r.structured = .object(o)
        }
        return r
      },
      ActionSpec("groups", "List groups", effect: .read, permissions: [.contacts]) { _, _ in
        let gs: [CNGroup]
        do { gs = try store.groups(matching: nil) } catch { throw ToolError.app("Failed to read contact groups", underlying: error) }
        return .items(gs.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }.map(groupJSON))
      },
    ])

  // MARK: - contacts_write

  static let labeledSchema: JSON = [
    "type": "array",
    "items": [
      "type": "object", "additionalProperties": false, "required": ["value"],
      "properties": [
        "label": ["type": "string"],
        "value": ["type": "string"],
      ],
    ],
  ]

  static let addressSchema: JSON = [
    "type": "array",
    "items": [
      "type": "object", "additionalProperties": false,
      "properties": [
        "label": ["type": "string"], "street": ["type": "string"], "sub_locality": ["type": "string"],
        "city": ["type": "string"], "state": ["type": "string"], "postal_code": ["type": "string"],
        "country": ["type": "string"], "iso_country_code": ["type": "string"],
      ],
    ],
  ]

  static let contactParams: [Param] = [
    Param("given_name", .string, nullable: true),
    Param("family_name", .string, nullable: true),
    Param("middle_name", .string, nullable: true),
    Param("nickname", .string, nullable: true),
    Param("organization", .string, nullable: true),
    Param("department", .string, nullable: true),
    Param("job_title", .string, nullable: true),
    Param("emails", .custom(schema: labeledSchema, check: .array), nullable: true),
    Param("phones", .custom(schema: labeledSchema, check: .array), nullable: true),
    Param("urls", .custom(schema: labeledSchema, check: .array), nullable: true),
    Param("addresses", .custom(schema: addressSchema, check: .array), nullable: true),
    Param("birthday", .string, "YYYY-MM-DD or --MM-DD", nullable: true),
    Param("note", .string, "Requires special entitlement (UNSUPPORTED if absent)", nullable: true),
  ]

  static let contactFieldNames = ContactsModel.writableFields

  /// Verify note availability before writing: fails the entire request with UNSUPPORTED rather than doing a partial write.
  static func checkNoteWritable(_ args: Args) throws {
    guard args.isPresent("note"), !noteAvailable() else { return }
    throw ToolError.unsupported(
      "This process cannot read or write contact notes (note); requires the \(noteEntitlement) entitlement. Remove note and retry.",
      details: ["unsupported_fields": ["note"], "backend": "Contacts.framework"])
  }

  /// Post-write verification: confirms re-fetched fields match what was written.
  static func verify(_ written: CNContact, _ back: CNContact, fields: [String]) -> Bool {
    ContactsModel.comparable(written, fields: fields) == ContactsModel.comparable(back, fields: fields)
  }

  static func writeKeys(includeNote: Bool) -> [CNKeyDescriptor] {
    ContactsModel.keys(for: ContactsModel.defaultGetFields + (includeNote ? ["note"] : []))
  }

  static let write = ToolSpec(
    name: "contacts_write", title: "Modify Contacts",
    description: "Null clears nullable fields; arrays replace entire list. Labels: home/work/other/mobile/iphone/main or custom.",
    group: "core", annotation: .W,
    params: [Param("id", .string, "contact:... or \"me\"")] + contactParams + [
      Param("name", .string),
      Param("group_id", .string, "cgroup:..."),
      Param("add_ids", .array(.string), "contact:... (add+remove <= 100)", maxItems: 100),
      Param("remove_ids", .array(.string), "contact:... (add+remove <= 100)", maxItems: 100),
      .requestID, .ifVersion,
    ],
    actions: [
      ActionSpec(
        "create", "Create contact", required: ["given_name|family_name|organization"],
        optional: contactFieldNames + ["request_id"], effect: .create, permissions: [.contacts],
        example: #"{"action":"create","family_name":"Smith","given_name":"Alex","phones":[{"label":"mobile","value":"+1 555-0100"}]}"#
      ) { args, ctx in
        try await ctx.idempotent(args) {
          try checkNoteWritable(args)
          let c = CNMutableContact()
          let applied = try ContactsModel.apply(args, to: c)
          if ContactsModel.displayName(c) == ContactsModel.unnamed {
            throw ToolError.invalid("At least one of given_name, family_name, or organization must be non-empty")
          }
          let req = CNSaveRequest()
          req.add(c, toContainerWithIdentifier: nil)
          try save(req, "create contact")
          let back = try? contact(TypedID.make("contact", c.identifier), keys: writeKeys(includeNote: args.has("note")))
          let verified = back.map { verify(c, $0, fields: applied) } ?? false
          let shown = back ?? c
          return .write(
            ContactsModel.json(shown, id: contactID(shown)), applied: applied, verified: verified,
            summary: "Created contact \"\(ContactsModel.displayName(c))\"")
        }
      },
      ActionSpec(
        "update", "Update contact", required: ["id"], optional: contactFieldNames + ["if_version"], effect: .modify,
        permissions: [.contacts],
        example: #"{"action":"update","id":"contact:…","emails":[{"label":"work","value":"a@example.com"}]}"#
      ) { args, _ in
        try checkNoteWritable(args)
        let keys = writeKeys(includeNote: args.isPresent("note"))
        let current = try contact(try args.requiredString("id"), keys: keys, allowMe: true)
        if let v = try args.string("if_version"), v != ContactsModel.version(current) {
          throw ToolError(.conflict, "Contact was modified (current version: \(ContactsModel.version(current) ?? "?"))", fix: "Read the contact again before updating")
        }
        guard let c = current.mutableCopy() as? CNMutableContact else { throw ToolError.app("Unable to modify contact") }
        let applied = try ContactsModel.apply(args, to: c)
        if applied.isEmpty { throw ToolError.invalid("No fields to update") }
        if ContactsModel.displayName(c) == ContactsModel.unnamed {
          throw ToolError.invalid("Updated contact would have neither a name nor an organization; keep at least one")
        }
        let req = CNSaveRequest()
        req.update(c)
        do { try save(req, "update contact") } catch let e as ToolError {
          // Save failure may still have partially applied changes; attach current state and version for verification.
          guard let now = try? contact(contactID(current), keys: keys) else { throw e }
          let changed = ContactsModel.version(now) != ContactsModel.version(current)
          let extra: JSON = JSON.obj([
            "current": ContactsModel.json(now, id: contactID(now)),
            "partially_applied": changed,
          ])
          throw ToolError(e.code, e.message + (changed ? "; contact data changed and may have been partially applied—check current" : ""), fix: e.fix,
            details: (e.details?.objectValue).map { JSON.object($0).merging(["state": extra]) } ?? extra)
        }
        let back = try? contact(contactID(c), keys: keys)
        let verified = back.map { verify(c, $0, fields: applied) } ?? false
        let shown = back ?? c
        return .write(
          ContactsModel.json(shown, id: contactID(shown)), applied: applied, verified: verified,
          summary: "Updated contact \"\(ContactsModel.displayName(shown))\"")
      },
      ActionSpec("group_create", "Create group", required: ["name"], effect: .create, permissions: [.contacts]) { args, _ in
        let g = CNMutableGroup()
        g.name = try args.requiredString("name")
        let req = CNSaveRequest()
        req.add(g, toContainerWithIdentifier: nil)
        try save(req, "create contact group")
        let back = try? group(TypedID.make("cgroup", g.identifier))
        return .write(groupJSON(back ?? g), applied: ["name"], verified: back?.name == g.name, summary: "Created contact group \"\(g.name)\"")
      },
      ActionSpec(
        "group_members", "Add/remove group members", required: ["group_id", "add_ids|remove_ids"], effect: .modify,
        permissions: [.contacts],
        example: #"{"action":"group_members","group_id":"cgroup:…","add_ids":["contact:…"]}"#
      ) { args, _ in
        let g = try group(try args.requiredString("group_id"))
        let keys: [CNKeyDescriptor] = [CNContactIdentifierKey as CNKeyDescriptor]
        let add = try (args.stringArray("add_ids") ?? []).map { try contact($0, keys: keys) }
        let remove = try (args.stringArray("remove_ids") ?? []).map { try contact($0, keys: keys) }
        if add.count + remove.count > 100 { throw ToolError.invalid("add_ids and remove_ids combined cannot exceed 100 per request") }
        let overlap = Set(add.map(\.identifier)).intersection(remove.map(\.identifier))
        if !overlap.isEmpty { throw ToolError.invalid("The same contact cannot be in both add_ids and remove_ids") }
        let req = CNSaveRequest()
        for c in add { req.addMember(c, to: g) }
        for c in remove { req.removeMember(c, from: g) }
        try save(req, "update group members")
        let now = Set((try? members(g).map(\.identifier)) ?? [])
        let verified = add.allSatisfy { now.contains($0.identifier) } && remove.allSatisfy { !now.contains($0.identifier) }
        var applied: [String] = []
        if !add.isEmpty { applied.append("add_ids") }
        if !remove.isEmpty { applied.append("remove_ids") }
        return .write(
          groupJSON(g), applied: applied, verified: verified,
          summary: "Updated group \"\(g.name)\": added \(add.count), removed \(remove.count)")
      },
    ])

  // MARK: - contacts_delete

  static let delete = ToolSpec(
    name: "contacts_delete", title: "Delete Contacts",
    description: "Delete contacts permanently (confirms when >1).",
    group: "core", annotation: .W,
    params: [.ids("contact:...")],
    actions: [
      ActionSpec(
        "", "Delete contacts", required: ["ids"], effect: .remove, recoverable: false,
        confirm: .when { args, _ in
          let ids = try args.ids()
          guard ids.count > 1 else { return nil }
          let names = ids.prefix(10).map { id in
            "• " + ((try? contact(id, keys: ContactsModel.keys(for: []))).map(ContactsModel.displayName) ?? id)
          }
          return "Delete \(ids.count) contacts? This cannot be undone:\n" + names.joined(separator: "\n") + (ids.count > 10 ? "\n..." : "")
        },
        permissions: [.contacts]
      ) { args, _ in
        let results = try args.ids().map { id -> BatchResult in
          do {
            let c = try contact(id, keys: ContactsModel.keys(for: []))
            guard let m = c.mutableCopy() as? CNMutableContact else { throw ToolError.app("Unable to delete contact") }
            let req = CNSaveRequest()
            req.delete(m)
            try save(req, "delete contact")
            return .success(id, item: ["name": .string(ContactsModel.displayName(c))])
          } catch { return .failure(id, error) }
        }
        return .results(results)
      },
    ])
}
