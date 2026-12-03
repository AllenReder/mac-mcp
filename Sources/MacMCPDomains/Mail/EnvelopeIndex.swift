import Foundation
import MacMCPCore

/// Read-only search over Mail's Envelope Index (~/Library/Mail/V*/MailData/Envelope Index). Requires Full Disk Access.
///
/// The schema varies across macOS versions. Required tables and columns are verified on open;
/// if any are missing, the caller falls back to AppleScript rather than guessing.
/// Date columns store Unix timestamps in seconds. `messages.ROWID` matches AppleScript's message `id`.
struct EnvelopeIndex {
  static let required: [String: [String]] = [
    "messages": ["ROWID", "subject", "sender", "date_received", "mailbox", "read", "flagged", "deleted"],
    "subjects": ["ROWID", "subject"],
    "addresses": ["ROWID", "address", "comment"],
    "mailboxes": ["ROWID", "url"],
  ]

  /// Locates Envelope Index under the latest V* directory.
  static func locate(home: String = NSHomeDirectory()) throws -> String? {
    let base = home + "/Library/Mail"
    let names: [String]
    do {
      names = try FileManager.default.contentsOfDirectory(atPath: base)
    } catch {
      if isPermissionError(error) {
        throw ToolError(
          .permissionDenied, "No permission to read \(base) (Full Disk Access required)",
          fix: "Allow mac-mcp in System Settings > Privacy & Security > Full Disk Access")
      }
      if isNotFoundError(error) { return nil }
      throw ToolError.app("Failed to read \(base): \(error.localizedDescription)")
    }
    let versions = names.compactMap { n -> (Int, String)? in
      guard n.hasPrefix("V"), let v = Int(n.dropFirst()) else { return nil }
      return (v, n)
    }.sorted { $0.0 > $1.0 }
    for (_, n) in versions {
      let p = "\(base)/\(n)/MailData/Envelope Index"
      if Darwin.access(p, F_OK) == 0 { return p }
      if errno == EPERM || errno == EACCES {
        throw ToolError(
          .permissionDenied, "No permission to read \(p) (Full Disk Access required)",
          fix: "Allow mac-mcp in System Settings > Privacy & Security > Full Disk Access")
      }
    }
    return nil
  }

  private static func isPermissionError(_ error: Error) -> Bool {
    let ns = error as NSError
    if ns.domain == NSCocoaErrorDomain && ns.code == NSFileReadNoPermissionError { return true }
    if ns.domain == NSPOSIXErrorDomain && (ns.code == Int(EPERM) || ns.code == Int(EACCES)) { return true }
    if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError { return isPermissionError(underlying) }
    return false
  }

  private static func isNotFoundError(_ error: Error) -> Bool {
    let ns = error as NSError
    if ns.domain == NSCocoaErrorDomain && (ns.code == NSFileReadNoSuchFileError || ns.code == NSFileNoSuchFileError) {
      return true
    }
    if ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOENT) { return true }
    if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError { return isNotFoundError(underlying) }
    return false
  }

  /// Throws if the database cannot be opened or has an unrecognized schema; the error message is surfaced as a warning when falling back to AppleScript.
  static func open() throws -> EnvelopeIndex {
    guard let path = try locate() else { throw ToolError.notFound("Mail Envelope Index") }
    let db = try SQLiteReader.open(path)
    let schema = try db.schema()
    let missing = SQLiteReader.missing(required, in: schema)
    if !missing.isEmpty {
      throw ToolError(
        .unsupported, "Unrecognized Envelope Index schema; missing: \(missing.joined(separator: ", "))",
        details: ["missing": .array(missing.map { .string($0) })])
    }
    return EnvelopeIndex(db: db, schema: schema)
  }

  let db: SQLiteReader
  let schema: [String: Set<String>]

  func has(_ table: String, _ column: String) -> Bool { schema[table]?.contains(column) ?? false }

  var hasRecipients: Bool {
    has("recipients", "message") && has("recipients", "address") && has("recipients", "type")
  }
  var hasAttachments: Bool { has("attachments", "message") }
  var hasSummaries: Bool { has("messages", "summary") && has("summaries", "ROWID") && has("summaries", "summary") }

  struct Filter {
    var query: String?
    var from: String?
    var to: String?
    var subject: String?
    /// Resolved to mailboxes.ROWID values.
    var mailboxRowIDs: [Int64]?
    var unread: Bool?
    var flagged: Bool?
    var hasAttachments: Bool?
    var after: Date?
    var before: Date?
    var limit: Int
    var offset: Int
  }

  /// Filter fields unsupported by this database schema.
  func unsupportedFields(_ f: Filter) -> [String] {
    var out: [String] = []
    if f.to != nil && !hasRecipients { out.append("to") }
    if f.hasAttachments != nil && !hasAttachments { out.append("has_attachments") }
    return out
  }

  /// Builds the search SQL, ordered newest received first.
  static func searchSQL(_ f: Filter, recipients: Bool, attachments: Bool, summaries: Bool, subjectPrefix: Bool, dateSent: Bool)
    -> (String, [SQLiteReader.Value])
  {
    var binds: [SQLiteReader.Value] = []
    var sql = """
      SELECT m.ROWID AS rowid, s.subject AS subject, \(subjectPrefix ? "m.subject_prefix" : "NULL") AS subject_prefix,
        a.address AS from_address, a.comment AS from_name, m.date_received AS date_received,
        \(dateSent ? "m.date_sent" : "NULL") AS date_sent, m.mailbox AS mailbox, m.read AS read, m.flagged AS flagged,
        \(summaries ? "sm.summary" : "NULL") AS snippet
      FROM messages m
      LEFT JOIN subjects s ON s.ROWID = m.subject
      LEFT JOIN addresses a ON a.ROWID = m.sender
      """
    if summaries { sql += "\nLEFT JOIN summaries sm ON sm.ROWID = m.summary" }
    var conds = ["m.deleted = 0"]
    func like(_ s: String) -> SQLiteReader.Value { .text(SQLiteReader.likeContains(s)) }
    if let q = f.query, !q.isEmpty {
      var parts = ["s.subject LIKE ? ESCAPE '\\'", "a.address LIKE ? ESCAPE '\\'", "a.comment LIKE ? ESCAPE '\\'"]
      binds += [like(q), like(q), like(q)]
      if summaries {
        parts.append("sm.summary LIKE ? ESCAPE '\\'")
        binds.append(like(q))
      }
      conds.append("(" + parts.joined(separator: " OR ") + ")")
    }
    if let from = f.from, !from.isEmpty {
      conds.append("(a.address LIKE ? ESCAPE '\\' OR a.comment LIKE ? ESCAPE '\\')")
      binds += [like(from), like(from)]
    }
    if let to = f.to, !to.isEmpty, recipients {
      conds.append(
        "EXISTS (SELECT 1 FROM recipients r JOIN addresses ra ON ra.ROWID = r.address WHERE r.message = m.ROWID AND (ra.address LIKE ? ESCAPE '\\' OR ra.comment LIKE ? ESCAPE '\\'))"
      )
      binds += [like(to), like(to)]
    }
    if let subj = f.subject, !subj.isEmpty {
      conds.append("s.subject LIKE ? ESCAPE '\\'")
      binds.append(like(subj))
    }
    if let boxes = f.mailboxRowIDs {
      if boxes.isEmpty {
        conds.append("0")
      } else {
        conds.append("m.mailbox IN (" + Array(repeating: "?", count: boxes.count).joined(separator: ",") + ")")
        binds += boxes.map { .int($0) }
      }
    }
    if let u = f.unread {
      conds.append("m.read = ?")
      binds.append(.int(u ? 0 : 1))
    }
    if let fl = f.flagged {
      conds.append("m.flagged = ?")
      binds.append(.int(fl ? 1 : 0))
    }
    if let att = f.hasAttachments, attachments {
      conds.append((att ? "" : "NOT ") + "EXISTS (SELECT 1 FROM attachments at WHERE at.message = m.ROWID)")
    }
    if let a = f.after {
      conds.append("m.date_received >= ?")
      binds.append(.int(Int64(a.timeIntervalSince1970.rounded(.down))))
    }
    if let b = f.before {
      conds.append("m.date_received < ?")
      binds.append(.int(Int64(b.timeIntervalSince1970.rounded(.up))))
    }
    sql += "\nWHERE " + conds.joined(separator: " AND ")
    sql += "\nORDER BY m.date_received DESC, m.ROWID DESC\nLIMIT ? OFFSET ?"
    binds += [.int(Int64(f.limit)), .int(Int64(f.offset))]
    return (sql, binds)
  }

  /// Maps mailbox ROWIDs to `MailID.Mailbox` values.
  func mailboxes() throws -> [Int64: MailID.Mailbox] {
    var out: [Int64: MailID.Mailbox] = [:]
    for r in try db.query("SELECT ROWID AS rowid, url FROM mailboxes") {
      guard let id = r["rowid"]?.int, let url = r["url"]?.string, let mb = MailID.Mailbox.fromURL(url) else { continue }
      out[id] = mb
    }
    return out
  }

  /// Runs the search and returns message summaries along with a pagination flag.
  func search(_ f: Filter, boxes: [Int64: MailID.Mailbox]) throws -> (items: [JSON], more: Bool) {
    var g = f
    g.limit = f.limit + 1
    let (sql, binds) = Self.searchSQL(
      g, recipients: hasRecipients, attachments: hasAttachments, summaries: hasSummaries,
      subjectPrefix: has("messages", "subject_prefix"), dateSent: has("messages", "date_sent"))
    let rows = try db.query(sql, binds)
    let more = rows.count > f.limit
    let page = Array(rows.prefix(f.limit))
    let ids = page.compactMap { $0["rowid"]?.int }
    let rcpts = (try? recipients(ids)) ?? [:]
    let items = page.compactMap { r -> JSON? in
      guard let rowid = r["rowid"]?.int else { return nil }
      guard let mbID = r["mailbox"]?.int, let mb = boxes[mbID] else { return nil }
      let from = r["from_address"]?.string.map { addr -> String in
        let n = r["from_name"]?.string ?? ""
        return n.isEmpty ? addr : "\(n) <\(addr)>"
      }
      let subject = (r["subject_prefix"]?.string ?? "") + (r["subject"]?.string ?? "")
      var snippet = r["snippet"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
      if let s = snippet, s.count > 200 { snippet = String(s.prefix(200)) + "…" }
      return JSON.obj([
        "id": MailID.Message(rowid: rowid, mailbox: mb).id,
        "subject": subject,
        "from": from,
        "to": rcpts[rowid],
        "date": r["date_received"]?.double.map { Date(timeIntervalSince1970: $0) },
        "date_sent": r["date_sent"]?.double.map { Date(timeIntervalSince1970: $0) },
        "mailbox_id": mb.id,
        "unread": r["read"]?.int.map { $0 == 0 },
        "flagged": r["flagged"]?.int.map { $0 != 0 },
        "snippet": snippet?.isEmpty == true ? nil : snippet,
      ])
    }
    return (items, more)
  }

  /// Fetches "To" recipients (type = 0) keyed by message ROWID.
  func recipients(_ rowids: [Int64]) throws -> [Int64: [String]] {
    guard hasRecipients, !rowids.isEmpty else { return [:] }
    let order = has("recipients", "position") ? "r.message, r.position" : "r.message, r.ROWID"
    let sql = """
      SELECT r.message AS message, ad.address AS address, ad.comment AS name
      FROM recipients r JOIN addresses ad ON ad.ROWID = r.address
      WHERE r.type = 0 AND r.message IN (\(Array(repeating: "?", count: rowids.count).joined(separator: ",")))
      ORDER BY \(order)
      """
    var out: [Int64: [String]] = [:]
    for r in try db.query(sql, rowids.map { .int($0) }) {
      guard let m = r["message"]?.int, let a = r["address"]?.string else { continue }
      let n = r["name"]?.string ?? ""
      out[m, default: []].append(n.isEmpty ? a : "\(n) <\(a)>")
    }
    return out
  }
}
