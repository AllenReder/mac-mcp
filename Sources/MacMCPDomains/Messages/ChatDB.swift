import Foundation
import MacMCPCore

/// Read-only queries against ~/Library/Messages/chat.db.
///
/// Verifies the schema on open: throws UNSUPPORTED listing missing fields if required tables/columns are absent.
/// Missing optional columns (e.g. `message.associated_message_type`) leave the corresponding output fields empty.
struct ChatDB {
  static var defaultPath: String { NSHomeDirectory() + "/Library/Messages/chat.db" }

  /// Required tables and columns.
  static let required: [String: [String]] = [
    "chat": ["ROWID", "guid", "chat_identifier"],
    "handle": ["ROWID", "id"],
    "chat_handle_join": ["chat_id", "handle_id"],
    "message": ["ROWID", "guid", "text", "attributedBody", "handle_id", "date", "is_from_me"],
    "chat_message_join": ["chat_id", "message_id"],
  ]

  let db: SQLiteReader
  let schema: [String: Set<String>]
  /// Whether `message.date` uses nanoseconds (High Sierra+) or seconds.
  let nanoseconds: Bool

  init(path: String = ChatDB.defaultPath) throws {
    db = try SQLiteReader.open(path)
    schema = try db.schema()
    let missing = SQLiteReader.missing(Self.required, in: schema)
    if !missing.isEmpty {
      throw ToolError(
        .unsupported, "Unrecognized chat.db schema; missing: \(missing.joined(separator: ", "))",
        details: ["missing": .array(missing.map { .string($0) }), "path": .string(path)])
    }
    let maxDate = try db.query("SELECT MAX(date) AS d FROM message").first?["d"]?.int ?? 0
    nanoseconds = Self.isNanoseconds(maxDate)
  }

  func has(_ table: String, _ column: String) -> Bool { schema[table]?.contains(column) ?? false }

  /// Returns "alias.column" if the column exists, or "NULL" otherwise.
  func col(_ alias: String, _ table: String, _ column: String) -> String {
    has(table, column) ? "\(alias).\(column)" : "NULL"
  }

  // MARK: - Timestamps

  static let appleEpoch: TimeInterval = 978_307_200

  static func isNanoseconds(_ raw: Int64) -> Bool { raw > 100_000_000_000 }

  static func date(_ raw: Int64?, nanoseconds: Bool) -> Date? {
    guard let raw, raw != 0 else { return nil }
    let secs = nanoseconds ? Double(raw) / 1e9 : Double(raw)
    return Date(timeIntervalSince1970: secs + appleEpoch)
  }

  static func raw(_ date: Date, nanoseconds: Bool) -> Int64 {
    let secs = date.timeIntervalSince1970 - appleEpoch
    return nanoseconds ? Int64(secs * 1e9) : Int64(secs)
  }

  func date(_ raw: Int64?) -> Date? { Self.date(raw, nanoseconds: nanoseconds) }
  func raw(_ date: Date) -> Int64 { Self.raw(date, nanoseconds: nanoseconds) }

  // MARK: - Chats

  struct Chat {
    var rowid: Int64
    var guid: String
    var identifier: String?
    var name: String?
    var service: String?
    var isGroup: Bool?
    var participants: [String]
    var lastDate: Date?
    var unread: Int?

    var json: JSON {
      JSON.obj([
        "id": TypedID.make("chat", guid),
        "name": name?.isEmpty == false ? name : (participants.isEmpty ? identifier : participants.joined(separator: ", ")),
        "identifier": identifier,
        "participants": participants,
        "service": service,
        "is_group": isGroup,
        "last_message_at": lastDate,
        "unread": unread,
      ])
    }
  }

  /// Builds the chat listing SQL. `query` matches display name, identifier, and participants; phone numbers match by digits.
  func chatsSQL(query: String?, guid: String? = nil, limit: Int, offset: Int) -> (String, [SQLiteReader.Value]) {
    var binds: [SQLiteReader.Value] = []
    let lastDate =
      has("chat_message_join", "message_date")
      ? "(SELECT MAX(cmj.message_date) FROM chat_message_join cmj WHERE cmj.chat_id = c.ROWID)"
      : "(SELECT MAX(m.date) FROM chat_message_join cmj JOIN message m ON m.ROWID = cmj.message_id WHERE cmj.chat_id = c.ROWID)"
    var unreadCond = "m.is_from_me = 0"
    if has("message", "is_read") { unreadCond += " AND m.is_read = 0" } else { unreadCond = "0" }
    if has("message", "associated_message_type") { unreadCond += " AND m.associated_message_type = 0" }
    if has("message", "item_type") { unreadCond += " AND m.item_type = 0" }
    let unread =
      has("message", "is_read")
      ? "(SELECT COUNT(*) FROM chat_message_join cmj JOIN message m ON m.ROWID = cmj.message_id WHERE cmj.chat_id = c.ROWID AND \(unreadCond))"
      : "NULL"
    var sql = """
      SELECT c.ROWID AS rowid, c.guid AS guid, c.chat_identifier AS identifier,
        \(col("c", "chat", "display_name")) AS name, \(col("c", "chat", "service_name")) AS service,
        \(col("c", "chat", "style")) AS style,
        \(lastDate) AS last_date, \(unread) AS unread,
        (SELECT group_concat(h.id, char(31)) FROM chat_handle_join chj JOIN handle h ON h.ROWID = chj.handle_id
          WHERE chj.chat_id = c.ROWID) AS participants
      FROM chat c
      """
    var conds: [String] = []
    if let guid {
      conds.append("c.guid = ?")
      binds.append(.text(guid))
    }
    if let q = query, !q.isEmpty {
      var parts = [
        "c.chat_identifier LIKE ? ESCAPE '\\'",
        "EXISTS (SELECT 1 FROM chat_handle_join chj JOIN handle h ON h.ROWID = chj.handle_id WHERE chj.chat_id = c.ROWID AND h.id LIKE ? ESCAPE '\\')",
      ]
      let pat = SQLiteReader.likeContains(q)
      binds.append(.text(pat))
      binds.append(.text(pat))
      if has("chat", "display_name") {
        parts.append("c.display_name LIKE ? ESCAPE '\\'")
        binds.append(.text(pat))
      }
      if let digits = Self.phoneDigits(q) {
        parts.append(
          "EXISTS (SELECT 1 FROM chat_handle_join chj JOIN handle h ON h.ROWID = chj.handle_id WHERE chj.chat_id = c.ROWID AND replace(replace(replace(replace(h.id, '+', ''), '-', ''), ' ', ''), '.', '') LIKE ?)"
        )
        binds.append(.text("%" + digits + "%"))
      }
      conds.append("(" + parts.joined(separator: " OR ") + ")")
    }
    if !conds.isEmpty { sql += "\nWHERE " + conds.joined(separator: " AND ") }
    sql += "\nORDER BY last_date IS NULL, last_date DESC, c.ROWID DESC\nLIMIT ? OFFSET ?"
    binds.append(.int(Int64(limit)))
    binds.append(.int(Int64(offset)))
    return (sql, binds)
  }

  func chats(query: String?, limit: Int, offset: Int) throws -> [Chat] {
    let (sql, binds) = chatsSQL(query: query, limit: limit, offset: offset)
    return try db.query(sql, binds).map(chat)
  }

  func chat(guid: String) throws -> Chat? {
    let (sql, binds) = chatsSQL(query: nil, guid: guid, limit: 1, offset: 0)
    return try db.query(sql, binds).first.map(chat)
  }

  private func chat(_ r: SQLiteReader.Row) -> Chat {
    let style = r["style"]?.int
    return Chat(
      rowid: r["rowid"]?.int ?? 0, guid: r["guid"]?.string ?? "", identifier: r["identifier"]?.string,
      name: r["name"]?.string, service: r["service"]?.string,
      isGroup: style.map { $0 == 43 },
      participants: (r["participants"]?.string ?? "").split(separator: "\u{1F}").map(String.init).sorted(),
      lastDate: date(r["last_date"]?.int), unread: r["unread"]?.int.map { Int($0) })
  }

  /// Extracts digits (at least 5) if the string contains only phone number characters.
  static func phoneDigits(_ s: String) -> String? {
    let allowed = CharacterSet(charactersIn: "+0123456789 -().")
    guard s.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
    let digits = s.filter(\.isNumber)
    return digits.count >= 5 ? String(digits) : nil
  }

  /// Returns whether two handles refer to the same person: case-insensitive for emails, or matching at least the last 8 digits for phone numbers.
  static func sameHandle(_ a: String, _ b: String) -> Bool {
    if a.contains("@") || b.contains("@") { return a.lowercased() == b.lowercased() }
    let da = a.filter(\.isNumber)
    let db = b.filter(\.isNumber)
    guard !da.isEmpty, !db.isEmpty else { return false }
    if da == db { return true }
    let n = min(da.count, db.count)
    guard n >= 8 else { return false }
    return da.suffix(n) == db.suffix(n)
  }

  // MARK: - Messages

  struct MessageFilter {
    var guid: String?
    var chatGUID: String?
    var since: Date?
    var before: Date?
    /// Search query: pre-filtered by `text` and `attributedBody` bytes in SQL, then matched accurately after decoding.
    var query: String?
    var fromMe: Bool?
    var limit: Int
    var offset: Int
  }

  /// Builds the message query SQL, ordered newest first.
  func messagesSQL(_ f: MessageFilter) -> (String, [SQLiteReader.Value]) {
    var binds: [SQLiteReader.Value] = []
    var sql = """
      SELECT m.ROWID AS rowid, m.guid AS guid, m.text AS text, m.attributedBody AS body, m.date AS date,
        m.is_from_me AS from_me, h.id AS handle, c.guid AS chat_guid,
        \(col("m", "message", "service")) AS service,
        \(col("m", "message", "is_read")) AS is_read,
        \(col("m", "message", "date_read")) AS date_read,
        \(col("m", "message", "date_delivered")) AS date_delivered,
        \(col("m", "message", "is_sent")) AS is_sent,
        \(col("m", "message", "is_delivered")) AS is_delivered,
        \(col("m", "message", "error")) AS error,
        \(col("m", "message", "cache_has_attachments")) AS has_attachments,
        \(col("m", "message", "associated_message_type")) AS assoc_type,
        \(col("m", "message", "associated_message_guid")) AS assoc_guid,
        \(col("m", "message", "thread_originator_guid")) AS thread_guid,
        \(col("m", "message", "item_type")) AS item_type,
        \(col("m", "message", "date_edited")) AS date_edited,
        \(col("m", "message", "date_retracted")) AS date_retracted
      FROM message m
      JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
      JOIN chat c ON c.ROWID = cmj.chat_id
      LEFT JOIN handle h ON h.ROWID = m.handle_id
      """
    var conds: [String] = []
    if let g = f.guid {
      conds.append("m.guid = ?")
      binds.append(.text(g))
    }
    if let g = f.chatGUID {
      conds.append("c.guid = ?")
      binds.append(.text(g))
    }
    if let s = f.since {
      conds.append("m.date >= ?")
      binds.append(.int(raw(s)))
    }
    if let b = f.before {
      conds.append("m.date < ?")
      binds.append(.int(raw(b)))
    }
    if let fm = f.fromMe {
      conds.append("m.is_from_me = ?")
      binds.append(.int(fm ? 1 : 0))
    }
    if let q = f.query, !q.isEmpty {
      // attributedBody is binary, so pre-filter by raw bytes for common case variants; exact case-insensitive matching runs after decoding
      var parts = ["m.text LIKE ? ESCAPE '\\'"]
      let forms = Self.caseForms(q)
      binds.append(.text(SQLiteReader.likeContains(q)))
      for form in forms {
        parts.append("instr(m.attributedBody, ?) > 0")
        binds.append(.blob(Data(form.utf8)))
      }
      conds.append("(" + parts.joined(separator: " OR ") + ")")
    }
    if !conds.isEmpty { sql += "\nWHERE " + conds.joined(separator: " AND ") }
    sql += "\nORDER BY m.date DESC, m.ROWID DESC\nLIMIT ? OFFSET ?"
    binds.append(.int(Int64(f.limit)))
    binds.append(.int(Int64(f.offset)))
    return (sql, binds)
  }

  struct Message {
    var rowid: Int64
    var guid: String
    var chatGUID: String?
    var fromMe: Bool
    var handle: String?
    var text: String?
    var decodeError: String?
    var date: Date?
    var service: String?
    var read: Bool?
    var dateRead: Date?
    var sent: Bool?
    var delivered: Bool?
    var error: Int64?
    var hasAttachments: Bool
    var reaction: String?
    var reactsTo: String?
    var replyTo: String?
    var isEvent: Bool
    var edited: Bool
    var retracted: Bool
    var attachments: [JSON] = []

    var json: JSON {
      JSON.obj([
        "id": TypedID.make("imsg", guid),
        "chat_id": chatGUID.map { TypedID.make("chat", $0) },
        "from_me": fromMe,
        "sender": fromMe ? "me" : handle,
        "text": text,
        "decode_error": decodeError,
        "date": date,
        "service": service,
        "read": fromMe ? nil : read,
        "read_at": dateRead,
        "delivered": fromMe ? delivered : nil,
        "error": (error ?? 0) != 0 ? error : nil,
        "reaction": reaction,
        "reacts_to": reactsTo.map { TypedID.make("imsg", $0) },
        "reply_to": replyTo.map { TypedID.make("imsg", $0) },
        "kind": isEvent ? "event" : (reaction != nil ? "reaction" : "message"),
        "edited": edited ? true : nil,
        "unsent": retracted ? true : nil,
        "attachments": attachments.isEmpty ? nil : attachments,
      ])
    }
  }

  func messages(_ f: MessageFilter) throws -> [Message] {
    let (sql, binds) = messagesSQL(f)
    var out = try db.query(sql, binds).map(message)
    let withAtt = out.filter(\.hasAttachments).map(\.rowid)
    if !withAtt.isEmpty, let atts = try? attachments(for: withAtt) {
      for i in out.indices { out[i].attachments = atts[out[i].rowid] ?? [] }
    }
    return out
  }

  /// Fetches a single message by GUID.
  func message(guid: String) throws -> Message? {
    try messages(MessageFilter(guid: guid, limit: 1, offset: 0)).first
  }

  private func message(_ r: SQLiteReader.Row) -> Message {
    var text = r["text"]?.string
    var decodeError: String?
    if text == nil || text?.isEmpty == true, let body = r["body"]?.data, !body.isEmpty {
      do { text = try TypedStream.decodeAttributedString(body).string } catch { decodeError = "\(error)" }
    }
    text = text.map(Self.cleanText)
    let assoc = r["assoc_type"]?.int ?? 0
    return Message(
      rowid: r["rowid"]?.int ?? 0, guid: r["guid"]?.string ?? "", chatGUID: r["chat_guid"]?.string,
      fromMe: (r["from_me"]?.int ?? 0) != 0, handle: r["handle"]?.string, text: text, decodeError: decodeError,
      date: date(r["date"]?.int), service: r["service"]?.string,
      read: r["is_read"]?.int.map { $0 != 0 }, dateRead: date(r["date_read"]?.int),
      sent: r["is_sent"]?.int.map { $0 != 0 }, delivered: r["is_delivered"]?.int.map { $0 != 0 },
      error: r["error"]?.int, hasAttachments: (r["has_attachments"]?.int ?? 0) != 0,
      reaction: Self.reactionName(assoc), reactsTo: assoc != 0 ? r["assoc_guid"]?.string.map(Self.stripPartPrefix) : nil,
      replyTo: r["thread_guid"]?.string, isEvent: (r["item_type"]?.int ?? 0) != 0,
      edited: (r["date_edited"]?.int ?? 0) != 0, retracted: (r["date_retracted"]?.int ?? 0) != 0)
  }

  /// Fetches attachments grouped by message ROWID, with stable GUID, filename, MIME type, size, and local path.
  func attachments(for rowids: [Int64]) throws -> [Int64: [JSON]] {
    guard schema["attachment"] != nil, schema["message_attachment_join"] != nil, !rowids.isEmpty else { return [:] }
    let placeholders = Array(repeating: "?", count: rowids.count).joined(separator: ",")
    let sql = """
      SELECT maj.message_id AS mid, a.guid AS guid, \(col("a", "attachment", "filename")) AS filename,
        \(col("a", "attachment", "transfer_name")) AS name, \(col("a", "attachment", "mime_type")) AS mime,
        \(col("a", "attachment", "total_bytes")) AS size
      FROM message_attachment_join maj JOIN attachment a ON a.ROWID = maj.attachment_id
      WHERE maj.message_id IN (\(placeholders))
      """
    var out: [Int64: [JSON]] = [:]
    for r in try db.query(sql, rowids.map { .int($0) }) {
      guard let mid = r["mid"]?.int else { continue }
      let path = r["filename"]?.string.map { ($0 as NSString).expandingTildeInPath }
      out[mid, default: []].append(
        JSON.obj([
          "guid": r["guid"]?.string,
          "name": r["name"]?.string ?? path.map { ($0 as NSString).lastPathComponent },
          "mime_type": r["mime"]?.string,
          "size": r["size"]?.int,
          "path": path,
        ]))
    }
    return out
  }

  /// Returns deduplicated common case variants of a search query.
  static func caseForms(_ q: String) -> [String] {
    var out: [String] = []
    let first = q.prefix(1).uppercased() + q.dropFirst()
    for f in [q, q.lowercased(), q.uppercased(), first, q.capitalized] where !out.contains(f) { out.append(f) }
    return out
  }

  /// Strips object replacement characters (U+FFFC) and trims whitespace.
  static func cleanText(_ s: String) -> String {
    s.replacingOccurrences(of: "\u{FFFC}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// Strips part prefixes from `associated_message_guid` (e.g. "p:0/GUID" or "bp:GUID").
  static func stripPartPrefix(_ s: String) -> String {
    if let slash = s.firstIndex(of: "/"), s.hasPrefix("p:") { return String(s[s.index(after: slash)...]) }
    if s.hasPrefix("bp:") { return String(s.dropFirst(3)) }
    return s
  }

  /// Maps tapback reaction type codes: 2000-2006 add, 3000-3006 remove.
  static func reactionName(_ t: Int64) -> String? {
    let names = [0: "love", 1: "like", 2: "dislike", 3: "laugh", 4: "emphasize", 5: "question", 6: "emoji"]
    if (2000...2006).contains(t) { return names[Int(t - 2000)] }
    if (3000...3006).contains(t) { return names[Int(t - 3000)].map { "remove_" + $0 } }
    return nil
  }
}
