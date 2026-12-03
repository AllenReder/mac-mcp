import CryptoKit
import Foundation
import MacMCPCore

/// mail_read / mail_write / mail_delete / mail_send.
///
/// Primary backend is Mail's AppleScript/JXA. `search` prefers Envelope Index (requires Full Disk Access)
/// and falls back to AppleScript if unreadable or unrecognized.
/// See `MailID` for ID formats. Reply and forward only create drafts; sending goes exclusively through `mail_send`.
enum MailTools {
  static var all: [ToolSpec] { [read, write, delete, send] }

  static let bundleID = "com.apple.mail"
  static let automation = Permission.automation(bundleID)

  // MARK: - Shared

  /// Executes JXA and maps script-thrown "NOT_FOUND: ..." errors to `.notFound`.
  static func runJS(_ source: String) async throws -> JSON {
    do { return try await Scripting.jxaJSON(source) } catch let e as ToolError {
      if e.code == .appError, let r = e.message.range(of: "NOT_FOUND: ") {
        throw ToolError(.notFound, "Not found: " + e.message[r.upperBound...])
      }
      throw e
    }
  }

  /// Checks Mail Automation permission. When Mail is not running, lets the script run (launching Mail and prompting if needed).
  static func requireAutomation(_ ctx: ToolContext) async throws {
    if let p = ctx.permissions, await p.status(of: automation) == "app_not_running" { return }
    try await ctx.require(automation)
  }

  static func date(_ ms: JSON?) -> Date? {
    guard let v = ms?.doubleValue, v > 0 else { return nil }
    return Date(timeIntervalSince1970: v / 1000)
  }

  static func addressList(_ j: JSON?) -> [String] {
    (j?.arrayValue ?? []).compactMap { r in
      guard let a = r["address"]?.stringValue else { return nil }
      if let n = r["name"]?.stringValue, !n.isEmpty, n != a { return "\(n) <\(a)>" }
      return a
    }
  }

  static let flagColors = ["red", "orange", "yellow", "green", "blue", "purple", "gray"]

  static func flagColor(_ index: Int?) -> String? {
    guard let i = index, i >= 0, i < flagColors.count else { return nil }
    return flagColors[i]
  }

  static let maxBody = 1_000_000

  static func clip(_ s: String?, _ warnings: inout [String]) -> String? {
    guard let s, s.count > maxBody else { return s }
    warnings.append("Body exceeded \(maxBody) characters and was truncated")
    return String(s.prefix(maxBody))
  }

  // MARK: - Drafts

  struct Draft {
    var id: MailID.Draft
    var raw: JSON

    var body: String { ChatDB.cleanText(raw["content"]?.stringValue ?? "") }
    var attachments: [String]? { raw["attachments"]?.arrayValue?.compactMap { $0.stringValue } }
    var recipients: [String] { addressList(raw["to"]) + addressList(raw["cc"]) + addressList(raw["bcc"]) }

    /// Content fingerprint of the draft; changes whenever subject, sender, recipients, body, or attachments change.
    var revision: String {
      let canon = JSON.obj([
        "subject": raw["subject"], "sender": raw["sender"], "content": raw["content"], "to": addressList(raw["to"]),
        "cc": addressList(raw["cc"]), "bcc": addressList(raw["bcc"]), "attachments": raw["attachments"],
      ])
      return SHA256.hash(data: canon.data()).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    var json: JSON {
      JSON.obj([
        "draft_id": id.id,
        "subject": raw["subject"]?.stringValue,
        "from": raw["sender"]?.stringValue,
        "to": addressList(raw["to"]),
        "cc": addressList(raw["cc"]),
        "bcc": addressList(raw["bcc"]),
        "body": body,
        "attachments": attachments,
        "revision": revision,
      ])
    }
  }

  static func readDraft(_ d: MailID.Draft) async throws -> Draft {
    try MailID.checkDraftAlive(d)
    return Draft(id: d, raw: try await runJS(MailScripts.draft(d.outgoingID)))
  }

  /// Runs a draft script and reads the draft back. If creation succeeded but read-back fails, returns an ID-only draft with the error message.
  static func runDraftScript(_ target: MailScripts.DraftTarget, _ f: MailScripts.DraftFields) async throws -> (
    draft: Draft, readError: String?
  ) {
    let desc = try await Scripting.applescript(MailScripts.draftScript(target, f))
    let oid = Int(desc.int32Value)
    guard oid != 0, let pid = MailID.mailPID() else { throw ToolError.app("Mail did not return a draft ID") }
    let d = MailID.Draft(pid: pid, outgoingID: oid)
    do {
      return (try await readDraft(d), nil)
    } catch {
      return (Draft(id: d, raw: .object([:])), "Draft was created, but reading it back failed: \(error.asToolError.message)")
    }
  }

  /// Builds the `ToolResult` for a draft mutation.
  static func draftResult(
    _ r: (draft: Draft, readError: String?), _ f: MailScripts.DraftFields, applied: [String], bodyReplaced: Bool,
    warnings: [String] = [], summary: String? = nil
  ) -> ToolResult {
    var w = warnings
    if let e = r.readError { w.append(e) }
    let ok = r.readError == nil && verify(r.draft, f, bodyReplaced: bodyReplaced)
    let item = r.readError == nil ? r.draft.json : JSON.obj(["draft_id": r.draft.id.id])
    return .write(item, applied: applied, verified: ok, warnings: w, summary: summary)
  }

  /// Verifies read-back draft fields: subject, recipient counts, body (if replaced), and attachment count.
  static func verify(_ d: Draft, _ f: MailScripts.DraftFields, bodyReplaced: Bool) -> Bool {
    if let s = f.subject, d.raw["subject"]?.stringValue != s { return false }
    if let l = f.to, addressList(d.raw["to"]).count != l.count { return false }
    if let l = f.cc, addressList(d.raw["cc"]).count != l.count { return false }
    if let l = f.bcc, addressList(d.raw["bcc"]).count != l.count { return false }
    if bodyReplaced, let b = f.body, d.body != ChatDB.cleanText(b) { return false }
    if let atts = d.attachments, atts.count < f.attachments.count { return false }
    return true
  }

  static func fields(_ args: Args, _ ctx: ToolContext) throws -> (MailScripts.DraftFields, [String]) {
    var f = MailScripts.DraftFields()
    var applied: [String] = []
    if let s = try args.string("subject") {
      f.subject = s
      applied.append("subject")
    }
    if let b = try args.string("body") {
      f.body = b
      applied.append("body")
    }
    for k in ["to", "cc", "bcc"] where args.isPresent(k) {
      let l = try MailID.parseAddresses(try args.stringArray(k)) ?? []
      switch k {
      case "to": f.to = l
      case "cc": f.cc = l
      default: f.bcc = l
      }
      applied.append(k)
    }
    if let a = try args.stringArray("attachments") {
      f.attachments = try Paths.resolveAll(a, config: ctx.config).map(\.path)
      applied.append("attachments")
    }
    if let a = try args.string("account_id") {
      f.account = try MailID.account(a)
      guard f.account != "local" else { throw ToolError.invalid("Local mailbox cannot be used as a sending account") }
      applied.append("account_id")
    }
    if let fmt = try args.string("format"), fmt != "text" {
      throw ToolError.unsupported("AppleScript only supports plain text bodies; HTML is not supported")
    }
    return (f, applied)
  }

  // MARK: - mail_read

  static func searchDB(_ args: Args) async throws -> ToolResult {
    let idx = try EnvelopeIndex.open()
    let boxes = try idx.mailboxes()
    let p = try args.page()
    let range = try args.range("date_range")
    var filter = EnvelopeIndex.Filter(
      query: try args.string("query"), from: try args.string("from"), to: try args.string("to"),
      subject: try args.string("subject"), unread: try args.bool("unread"), flagged: try args.bool("flagged"),
      hasAttachments: try args.bool("has_attachments"), after: range?.start?.date, before: range?.end?.date,
      limit: p.limit, offset: p.offset)
    let unsupported = idx.unsupportedFields(filter)
    if !unsupported.isEmpty {
      throw ToolError.unsupported(
        "This version of Envelope Index does not support filtering by \(unsupported.joined(separator: ", "))",
        details: ["missing_tables": .array(unsupported.map { .string($0) })])
    }
    func matches(_ a: MailID.Mailbox, _ b: MailID.Mailbox) -> Bool {
      a.account == b.account && a.path.caseInsensitiveCompare(b.path) == .orderedSame
    }
    var allowed: Set<Int64>?
    if let ids = try args.stringArray("mailbox_ids") {
      var s = Set<Int64>()
      for id in ids {
        let want = try MailID.Mailbox.parse(id: id)
        let hits = boxes.filter { matches($0.value, want) }.map(\.key)
        if hits.isEmpty { throw ToolError.notFound("mailbox \(id)") }
        s.formUnion(hits)
      }
      allowed = s
    }
    if let a = try args.string("account_id") {
      let acct = try MailID.account(a)
      let s = Set(boxes.filter { $0.value.account == acct }.map(\.key))
      allowed = allowed.map { $0.intersection(s) } ?? s
    }
    filter.mailboxRowIDs = allowed.map { Array($0).sorted() }
    let (items, more) = try idx.search(filter, boxes: boxes)
    return .items(items, next: more ? Pagination.encode(p.offset + p.limit) : nil)
  }

  static func searchScript(_ args: Args, warnings: [String]) async throws -> ToolResult {
    var unsupported: [String: JSON] = [:]
    if args.has("to") { unsupported["to"] = "DB (Envelope Index, requires Full Disk Access)" }
    if args.has("has_attachments") { unsupported["has_attachments"] = "DB (Envelope Index, requires Full Disk Access)" }
    if !unsupported.isEmpty {
      throw ToolError.unsupported(
        "AppleScript backend does not support filtering by \(unsupported.keys.sorted().joined(separator: ", ")); " + warnings.joined(separator: "; "),
        details: .object(unsupported))
    }
    let p = try args.page()
    let range = try args.range("date_range")
    let whose = MailScripts.whoseClause(
      query: try args.string("query"), from: try args.string("from"), subject: try args.string("subject"),
      unread: try args.bool("unread"), flagged: try args.bool("flagged"), after: range?.start?.date, before: range?.end?.date)
    let boxes = try args.stringArray("mailbox_ids").map { try $0.map { try MailID.Mailbox.parse(id: $0) } }
    let account = try args.string("account_id").map(MailID.account)
    var w = warnings
    if boxes == nil {
      w.append(account == nil ? "AppleScript backend only searches the unified Inbox by default; pass mailbox_ids or account_id to widen the scope" : "AppleScript searches mailboxes one by one and may be slow for accounts with many mailboxes")
    }
    w.append("AppleScript backend query only matches subject and sender, and does not return snippets")
    let r = try await runJS(MailScripts.search(boxes: boxes, account: account, whose: whose, offset: p.offset, limit: p.limit))
    let total = r["total"]?.intValue ?? 0
    let items = (r["items"]?.arrayValue ?? []).compactMap { it -> JSON? in
      guard let rowid = it["rowid"]?.intValue, let acct = it["account"]?.stringValue, let path = it["path"]?.stringValue else {
        return nil
      }
      let mb = MailID.Mailbox(account: acct, path: path)
      return JSON.obj([
        "id": MailID.Message(rowid: Int64(rowid), mailbox: mb).id,
        "subject": it["subject"]?.stringValue,
        "from": it["from"]?.stringValue,
        "to": it["to"]?.arrayValue?.compactMap { $0.stringValue },
        "date": date(it["date"]),
        "mailbox_id": mb.id,
        "unread": it["read"]?.boolValue.map { !$0 },
        "flagged": it["flagged"]?.boolValue,
      ])
    }
    let end = p.offset + p.limit
    return .items(items, next: end < total ? Pagination.encode(end) : nil, warnings: w)
  }

  static let read = ToolSpec(
    name: "mail_read", title: "Read Mail",
    description: "Search prefers Envelope Index (requires FDA), else AppleScript.",
    group: "comms", annotation: .R,
    params: [
      Param("account_id", .string, "maccount:..."),
      Param("query", .string, "Match subject/sender/snippet"),
      Param("from", .string),
      Param("to", .string, "Requires FDA"),
      Param("subject", .string),
      Param("mailbox_ids", .array(.string), "mailbox:..."),
      Param("unread", .boolean),
      Param("flagged", .boolean),
      Param("has_attachments", .boolean, "Requires FDA"),
      .range("date_range", "Received [start, end)"),
      .limit, .cursor,
      .id("mail:..."),
      Param("format", .enumeration(["text", "html"]), "Default text"),
      Param("include_headers", .boolean),
      Param("draft_id", .string, "draft:..."),
    ],
    actions: [
      ActionSpec(
        "mailboxes", "List mailboxes & unread counts", optional: ["account_id"], effect: .read, permissions: [automation]
      ) { args, _ in
        let acct = try args.string("account_id").map(MailID.account)
        let r = try await runJS(MailScripts.mailboxes(account: acct))
        let items = (r.arrayValue ?? []).map { a -> JSON in
          let aid = a["id"]?.stringValue ?? "local"
          let boxes = (a["mailboxes"]?.arrayValue ?? []).map { b -> JSON in
            let path = b["path"]?.stringValue ?? b["name"]?.stringValue ?? ""
            return JSON.obj([
              "id": MailID.Mailbox(account: aid, path: path).id, "name": b["name"]?.stringValue, "path": path,
              "unread": b["unread"]?.intValue,
            ])
          }
          return JSON.obj([
            "id": TypedID.make("maccount", aid), "name": a["name"]?.stringValue, "type": a["type"]?.stringValue,
            "emails": a["emails"], "enabled": a["enabled"]?.boolValue, "mailboxes": boxes,
          ])
        }
        if let acct, items.isEmpty { throw ToolError.notFound("mail account \(acct)") }
        return .items(items)
      },
      ActionSpec(
        "search", "Search (newest first)",
        optional: [
          "query", "from", "to", "subject", "mailbox_ids", "account_id", "unread", "flagged", "has_attachments", "date_range",
          "limit", "cursor",
        ],
        effect: .read,
        example: #"{"action":"search","from":"bank","unread":true,"date_range":{"start":"2026-11-01"}}"#
      ) { args, ctx in
        do {
          return try await searchDB(args)
        } catch let e as ToolError where e.code == .permissionDenied || e.code == .notFound && e.message.contains("Envelope")
          || e.code == .unsupported && e.message.contains("Unrecognized Envelope Index schema") || e.code == .appError
        {
          try await requireAutomation(ctx)
          return try await searchScript(args, warnings: ["Did not use Envelope Index (\(e.message)); fell back to AppleScript"])
        }
      },
      ActionSpec(
        "get", "Read message", required: ["id"], optional: ["format", "include_headers"], effect: .read,
        permissions: [automation]
      ) { args, _ in
        let m = try MailID.Message.parse(try args.requiredString("id"))
        let html = try args.string("format") == "html"
        let r = try await runJS(MailScripts.get(m, text: true, source: html, headers: try args.bool("include_headers") ?? false))
        var warnings: [String] = []
        var body = r["content"]?.stringValue
        if html {
          let parts = MIME.bodies(r["source"]?.stringValue ?? "")
          if let h = parts.html {
            body = h
          } else {
            warnings.append("This message has no HTML body; returning plain text")
            body = parts.text ?? body
          }
        }
        body = clip(body, &warnings)
        let atts = (r["attachments"]?.arrayValue ?? []).map { a in
          JSON.obj([
            "attachment_id": a["id"]?.stringValue.map { TypedID.make("mattach", $0) }, "name": a["name"]?.stringValue,
            "size": a["size"]?.intValue, "mime_type": a["mime_type"]?.stringValue, "downloaded": a["downloaded"]?.boolValue,
          ])
        }
        let item = JSON.obj([
          "id": m.id,
          "subject": r["subject"]?.stringValue,
          "from": r["from"]?.stringValue,
          "reply_to": r["reply_to"]?.stringValue,
          "to": addressList(r["to"]),
          "cc": addressList(r["cc"]),
          "bcc": addressList(r["bcc"]).isEmpty ? nil : addressList(r["bcc"]),
          "date": date(r["date"]),
          "date_sent": date(r["date_sent"]),
          "mailbox_id": m.mailbox.id,
          "unread": r["read"]?.boolValue.map { !$0 },
          "flagged": r["flagged"]?.boolValue,
          "flag_color": (r["flagged"]?.boolValue == true) ? flagColor(r["flag_index"]?.intValue) : nil,
          "junk": r["junk"]?.boolValue,
          "message_id_header": r["message_id"]?.stringValue,
          "size": r["size"]?.intValue,
          "format": html ? "html" : "text",
          "body": body,
          "attachments": atts,
          "headers": r["headers"]?.stringValue,
        ])
        return .item(item, warnings: warnings)
      },
      ActionSpec(
        "draft_get", "Read draft", required: ["draft_id"], effect: .read, permissions: [automation],
        availability: { .unverified("Stability of draft IDs (outgoing message id) is not yet verified") }
      ) { args, _ in
        let d = try await readDraft(try MailID.Draft.parse(try args.requiredString("draft_id")))
        var w: [String] = []
        if d.attachments == nil { w.append("Could not read draft attachment list") }
        return .item(d.json, warnings: w)
      },
    ])

  // MARK: - mail_write

  static let write = ToolSpec(
    name: "mail_write", title: "Modify Mail and Drafts",
    description: "Drafts do not send (use mail_send; draft IDs expire when Mail quits). Addresses: \"Name <addr>\" or \"addr\". draft_update replaces arrays; null clears to/cc/bcc.",
    group: "comms", annotation: .W,
    params: [
      Param("draft_id", .string, "draft:..."),
      Param("body", .string, "Plain text; prepended on reply/forward"),
      Param("to", .array(.string), nullable: true),
      Param("cc", .array(.string), nullable: true),
      Param("bcc", .array(.string), nullable: true),
      Param("subject", .string),
      Param("format", .enumeration(["text", "html"]), "Only text supported"),
      Param("attachments", .array(.string), "File paths"),
      Param("account_id", .string, "maccount:..."),
      .requestID,
      Param("message_id", .string, "mail:..."),
      Param("reply_all", .boolean),
      .ids("mail:..."),
      Param("read", .boolean),
      Param("flagged", .boolean),
      Param("flag_color", .enumeration(flagColors), "Also sets flagged"),
      Param("mailbox_id", .string, "mailbox:... (moving invalidates ID)"),
      Param("junk", .boolean),
      Param("attachment_id", .string, "mattach:..."),
      Param("dest_dir", .string, "Export dir"),
      Param("overwrite", .boolean),
    ],
    actions: [
      ActionSpec(
        "draft_create", "Create draft", required: ["body"],
        optional: ["to", "cc", "bcc", "subject", "format", "attachments", "account_id", "request_id"],
        effect: .create, permissions: [automation],
        example: #"{"action":"draft_create","to":["Alice Smith <alice@example.com>"],"subject":"Weekly Report","body":"Please see attached.","attachments":["~/Documents/weekly-report.pdf"]}"#
      ) { args, ctx in
        try await ctx.idempotent(args) {
          let (f, applied) = try fields(args, ctx)
          let r = try await runDraftScript(.create, f)
          return draftResult(
            r, f, applied: applied, bodyReplaced: true,
            warnings: ["Draft IDs are only valid for the current Mail session; attempted to save the draft to the Drafts mailbox"],
            summary: "Created draft \"\(f.subject ?? "")\"")
        }
      },
      ActionSpec(
        "draft_update", "Update draft", required: ["draft_id"],
        optional: ["to", "cc", "bcc", "subject", "body", "format", "attachments", "account_id"],
        effect: .modify, permissions: [automation],
        availability: { .unverified("Stability of draft IDs (outgoing message id) is not yet verified") }
      ) { args, ctx in
        let id = try MailID.Draft.parse(try args.requiredString("draft_id"))
        let cur = try await readDraft(id)
        var (f, applied) = try fields(args, ctx)
        if applied.isEmpty { throw ToolError.invalid("No fields specified to update") }
        var warnings: [String] = []
        // Updating body clears attachments and updating attachments requires rewriting body, so rewrite both when either changes.
        if args.has("body") || args.has("attachments") {
          if f.body == nil { f.body = cur.body }
          if !args.has("attachments") {
            if let old = cur.attachments {
              f.attachments = old
            } else {
              warnings.append("Could not read existing attachments; updating the body may drop them—verify with draft_get")
            }
          }
        }
        let r = try await runDraftScript(.existing(id.outgoingID), f)
        return draftResult(r, f, applied: applied, bodyReplaced: true, warnings: warnings)
      },
      ActionSpec(
        "reply_draft", "Create reply draft", required: ["message_id", "body"], optional: ["reply_all", "attachments"],
        effect: .create, permissions: [automation],
        example: #"{"action":"reply_draft","message_id":"mail:12345:UUID/INBOX","body":"Got it, thanks."}"#,
        availability: { .unverified("Preservation of quoted content in hidden reply windows and draft ID stability are not yet verified") }
      ) { args, ctx in
        let m = try MailID.Message.parse(try args.requiredString("message_id"))
        let (f, applied) = try fields(args, ctx)
        let r = try await runDraftScript(.reply(m, all: try args.bool("reply_all") ?? false), f)
        var w: [String] = []
        if r.readError == nil && r.draft.recipients.isEmpty { w.append("Reply draft has no recipients; please verify") }
        return draftResult(r, f, applied: applied + ["message_id"], bodyReplaced: false, warnings: w)
      },
      ActionSpec(
        "forward_draft", "Create forward draft", required: ["message_id"],
        optional: ["to", "cc", "bcc", "body", "attachments"], effect: .create, permissions: [automation],
        availability: { .unverified("Preservation of original attachments in hidden forward windows and draft ID stability are not yet verified") }
      ) { args, ctx in
        let m = try MailID.Message.parse(try args.requiredString("message_id"))
        let (f, applied) = try fields(args, ctx)
        let r = try await runDraftScript(.forward(m), f)
        return draftResult(r, f, applied: applied + ["message_id"], bodyReplaced: false)
      },
      ActionSpec(
        "update", "State or move", required: ["ids"],
        optional: ["read", "flagged", "flag_color", "mailbox_id", "junk"], effect: .modify, permissions: [automation],
        example: #"{"action":"update","ids":["mail:12345:UUID/INBOX"],"read":true,"flag_color":"red"}"#
      ) { args, _ in
        let ms = try args.ids().map(MailID.Message.parse)
        var ops: [String: JSON] = [:]
        if let r = try args.bool("read") { ops["read"] = .bool(r) }
        if let fl = try args.bool("flagged") { ops["flagged"] = .bool(fl) }
        if let c = try args.string("flag_color") {
          if try args.bool("flagged") == false { throw ToolError.invalid("flag_color conflicts with flagged: false") }
          ops["flag_index"] = .number(Double(flagColors.firstIndex(of: c) ?? 0))
          ops["flagged"] = .bool(true)
        }
        if let j = try args.bool("junk") { ops["junk"] = .bool(j) }
        var target: MailID.Mailbox?
        if let mb = try args.string("mailbox_id") {
          target = try MailID.Mailbox.parse(id: mb)
          ops["move"] = .array([.string(target!.account), .string(target!.path)])
        }
        if ops.isEmpty { throw ToolError.invalid("No fields specified to update") }
        let r = try await runJS(MailScripts.update(ms, ops: .object(ops)))
        let rows = r.arrayValue ?? []
        let results = ms.enumerated().map { i, m -> BatchResult in
          let row = i < rows.count ? rows[i] : .null
          guard row["ok"]?.boolValue == true else {
            let code = row["code"]?.stringValue == "NOT_FOUND" ? ErrorCode.notFound : .appError
            return .failure(m.id, ToolError(code, row["message"]?.stringValue ?? "Update failed"))
          }
          let after = row["after"]
          return .success(
            m.id,
            item: JSON.obj([
              "unread": after?["read"]?.boolValue.map { !$0 },
              "flagged": after?["flagged"]?.boolValue,
              "flag_color": after?["flagged"]?.boolValue == true ? flagColor(after?["flag_index"]?.intValue) : nil,
              "junk": after?["junk"]?.boolValue,
              "moved_to": target?.id,
              "note": target == nil ? nil : "Original ID is invalid after moving; find the moved message with mail_read search",
            ]))
        }
        return .results(results)
      },
      ActionSpec(
        "attachment_export", "Export attachment", required: ["message_id", "attachment_id", "dest_dir"],
        optional: ["overwrite"], effect: .create, permissions: [automation],
        availability: { .unverified("Whether Mail's save command can write to arbitrary directories is not yet verified") }
      ) { args, ctx in
        let m = try MailID.Message.parse(try args.requiredString("message_id"))
        let aid = try MailID.attachment(try args.requiredString("attachment_id"))
        let dir = try Paths.outputDirectory(try args.requiredString("dest_dir"), config: ctx.config)
        let overwrite = try args.bool("overwrite") ?? false
        let info = try await runJS(MailScripts.attachmentInfo(m, attachmentID: aid))
        let name = info["name"]?.stringValue ?? aid
        let out = try Paths.outputFile(in: dir, name: name, overwrite: overwrite)
        if overwrite, FileManager.default.fileExists(atPath: out.path) { try? FileManager.default.removeItem(at: out) }
        _ = try await runJS(MailScripts.saveAttachment(m, attachmentID: aid, to: out.path))
        let attrs = try? FileManager.default.attributesOfItem(atPath: out.path)
        let size = (attrs?[.size] as? NSNumber)?.intValue
        return .write(
          JSON.obj(["path": out.path, "name": name, "size": size, "attachment_id": TypedID.make("mattach", aid)]),
          applied: ["file"], verified: attrs != nil, summary: "Exported \(out.path)")
      },
    ])

  // MARK: - mail_delete

  static let delete = ToolSpec(
    name: "mail_delete", title: "Delete Mail",
    description: "Move messages to Trash (confirms when >1).",
    group: "comms", annotation: .W,
    params: [.ids("mail:...")],
    actions: [
      ActionSpec(
        "", "Delete messages", required: ["ids"], effect: .remove, recoverable: true,
        confirm: .when { args, _ in
          let ms = try args.ids().map(MailID.Message.parse)
          guard ms.count > 1 else { return nil }
          let subjects = (try? await runJS(MailScripts.subjects(Array(ms.prefix(10)))))?.arrayValue ?? []
          let lines = subjects.map { "· " + ($0.stringValue ?? "(not found)") }
          return "Move \(ms.count) messages to Trash:\n" + lines.joined(separator: "\n") + (ms.count > 10 ? "\n…" : "")
        },
        permissions: [automation]
      ) { args, _ in
        let ms = try args.ids().map(MailID.Message.parse)
        let r = try await runJS(MailScripts.delete(ms))
        let rows = r.arrayValue ?? []
        let results = ms.enumerated().map { i, m -> BatchResult in
          let row = i < rows.count ? rows[i] : .null
          guard row["ok"]?.boolValue == true else {
            let code = row["code"]?.stringValue == "NOT_FOUND" ? ErrorCode.notFound : .appError
            return .failure(m.id, ToolError(code, row["message"]?.stringValue ?? "Delete failed"))
          }
          return .success(m.id, item: JSON.obj(["status": "moved_to_trash", "subject": row["subject"]?.stringValue]))
        }
        return .results(results)
      },
    ])

  // MARK: - mail_send

  /// Stores draft fingerprints captured at confirmation time; raises CONFLICT if the draft changes before send.
  actor ConfirmedDrafts {
    static let shared = ConfirmedDrafts()
    private var entries: [String: (revision: String, at: Date)] = [:]

    func record(_ id: String, _ revision: String) { entries[id] = (revision, Date()) }

    func take(_ id: String) -> (revision: String, at: Date)? {
      defer { entries[id] = nil }
      return entries[id]
    }
  }

  static func confirmText(_ d: Draft) -> String {
    var s = "Send email via Mail:\n"
    s += "From: \(d.raw["sender"]?.stringValue ?? "Default")\n"
    s += "To: \(addressList(d.raw["to"]).joined(separator: ", "))\n"
    let cc = addressList(d.raw["cc"])
    let bcc = addressList(d.raw["bcc"])
    if !cc.isEmpty { s += "CC: \(cc.joined(separator: ", "))\n" }
    if !bcc.isEmpty { s += "BCC: \(bcc.joined(separator: ", "))\n" }
    s += "Subject: \(d.raw["subject"]?.stringValue ?? "")\n"
    if let atts = d.attachments, !atts.isEmpty {
      s += "Attachments: \(atts.map { ($0 as NSString).lastPathComponent }.joined(separator: ", "))\n"
    }
    let body = d.body
    s += "\n" + (body.count > 300 ? String(body.prefix(300)) + "…" : body)
    return s
  }

  static let send = ToolSpec(
    name: "mail_send", title: "Send Mail",
    description: "Send a mail_write draft externally (confirms by default; re-confirms if modified).",
    group: "comms", annotation: .W,
    params: [
      Param("draft_id", .string, "draft:..."),
      Param("expected_revision", .string, "From draft_get (CONFLICT if changed)"),
      .requestID,
    ],
    actions: [
      ActionSpec(
        "", "Send a draft", required: ["draft_id"], optional: ["expected_revision", "request_id"], effect: .send,
        recoverable: false,
        confirm: .when { args, _ in
          let id = try MailID.Draft.parse(try args.requiredString("draft_id"))
          let d = try await readDraft(id)
          await ConfirmedDrafts.shared.record(id.id, d.revision)
          return confirmText(d)
        },
        permissions: [automation],
        example: #"{"draft_id":"draft:812-3","expected_revision":"9f2c4a1b0d3e5f67"}"#,
        availability: { .unverified("Sending by draft ID is not yet verified") }
      ) { args, ctx in
        try await ctx.idempotent(args) {
          let id = try MailID.Draft.parse(try args.requiredString("draft_id"))
          let d = try await readDraft(id)
          if let exp = try args.string("expected_revision"), exp != d.revision {
            throw ToolError(.conflict, "Draft has changed (current revision \(d.revision))", fix: "Review the draft with mail_read draft_get before sending")
          }
          if let c = await ConfirmedDrafts.shared.take(id.id) {
            if c.revision != d.revision {
              throw ToolError(.conflict, "Draft was modified after confirmation; re-confirmation is required", fix: "Call mail_send again")
            }
            // Measured from confirmation request: dialog waits up to 120s, plus a 2-minute grace window
            if Date().timeIntervalSince(c.at) > 240 {
              throw ToolError(.conflict, "Confirmation expired (more than 4 minutes since confirmation was requested)", fix: "Call mail_send again")
            }
          }
          if d.recipients.isEmpty { throw ToolError.invalid("Draft has no recipients") }
          let subject = d.raw["subject"]?.stringValue ?? ""
          // Verification hint: `arguments` can be passed directly to the tool
          let check = JSON.obj([
            "tool": "mail_read",
            "arguments": JSON.obj([
              "action": "search", "subject": subject, "to": addressList(d.raw["to"]).first,
              "date_range": JSON.obj(["start": Date().addingTimeInterval(-60)]),
            ]),
          ])
          let ok: Bool
          do {
            ok = try await Scripting.applescript(MailScripts.sendScript(id.outgoingID)).booleanValue
          } catch let e as ToolError where e.code == .timeout {
            return .receipt(
              JSON.obj(["outcome": "unknown", "draft_id": id.id, "check": check]),
              summary: "Send timed out and outcome is unknown; do not resend immediately—check Sent mailbox first")
          }
          guard ok else { throw ToolError.app("Mail reported send failure; draft was kept") }
          return .receipt(
            JSON.obj(["outcome": "sent", "subject": subject, "recipients": d.recipients, "check": check]),
            summary: "Handed off \"\(subject)\" to Mail for sending")
        }
      },
    ])
}
