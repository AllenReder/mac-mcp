import Foundation
import OSAKit
import SQLite3
import Testing

@testable import MacMCPCore
@testable import MacMCPDomains

// All fixtures are synthesized in-test: attributedBody is archived via NSArchiver and SQLite DBs live in a temp directory, never touching the user's chat.db or Envelope Index.

// MARK: - Helpers

private func archived(_ s: NSAttributedString) -> Data { NSArchiver.archivedData(withRootObject: s) }

private func tempDir() -> URL {
  let u = FileManager.default.temporaryDirectory.appendingPathComponent("mac-mcp-test-\(UUID().uuidString)")
  try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
  return u
}

/// Creates a writable temporary SQLite database and runs DDL/insert statements, binding parameters positionally to "?".
private func makeDB(_ path: String, _ statements: [(String, [Any?])]) throws {
  var db: OpaquePointer?
  guard sqlite3_open(path, &db) == SQLITE_OK else { throw ToolError.app("open") }
  defer { sqlite3_close(db) }
  let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
  for (sql, binds) in statements {
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
      throw ToolError.app("prepare \(sql): \(String(cString: sqlite3_errmsg(db)))")
    }
    for (i, b) in binds.enumerated() {
      let idx = Int32(i + 1)
      switch b {
      case let d as Data: _ = d.withUnsafeBytes { sqlite3_bind_blob(stmt, idx, $0.baseAddress, Int32(d.count), transient) }
      case let s as String: sqlite3_bind_text(stmt, idx, s, -1, transient)
      case let n as Int: sqlite3_bind_int64(stmt, idx, Int64(n))
      case let n as Int64: sqlite3_bind_int64(stmt, idx, n)
      default: sqlite3_bind_null(stmt, idx)
      }
    }
    guard sqlite3_step(stmt) == SQLITE_DONE else { throw ToolError.app("step \(sql): \(String(cString: sqlite3_errmsg(db)))") }
    sqlite3_finalize(stmt)
  }
}

// MARK: - typedstream

@Test func typedStreamDecodesAttributedBody() throws {
  let s = NSMutableAttributedString(string: "Hi 你好 😀")
  s.addAttribute(.init("__kIMMessagePartAttributeName"), value: NSNumber(value: 0), range: NSRange(location: 0, length: s.length))
  s.addAttribute(.init("__kIMFileTransferGUIDAttributeName"), value: "at_0_ABC" as NSString, range: NSRange(location: 3, length: 2))
  let a = try TypedStream.decodeAttributedString(archived(s))
  #expect(a.string == "Hi 你好 😀")
  #expect(a.runs.count == 3)
  #expect(a.runs.map(\.range.length) == [3, 2, 3])
  #expect(a.runs[0].attributes["__kIMMessagePartAttributeName"] as? Int64 == 0)
  #expect(a.runs[1].attributes["__kIMFileTransferGUIDAttributeName"] as? String == "at_0_ABC")
  // Third run reuses the first run's attribute dictionary by index reference
  #expect(a.runs[2].attributes["__kIMMessagePartAttributeName"] as? Int64 == 0)
  #expect(a.runs[2].attributes["__kIMFileTransferGUIDAttributeName"] == nil)
}

@Test func typedStreamLongStringsAndRunLengths() throws {
  for n in [127, 128, 300, 40_000, 70_000] {
    let a = try TypedStream.decodeAttributedString(archived(NSAttributedString(string: String(repeating: "x", count: n))))
    #expect(a.string.count == n)
    #expect(a.runs.first?.range.length == n)
  }
  // Multiple runs of varying lengths (verifies unsigned length encoding)
  let s = NSMutableAttributedString(string: String(repeating: "a", count: 130 + 200 + 40_000 + 5))
  let key = NSAttributedString.Key("k")
  var loc = 0
  for (i, len) in [130, 200, 40_000, 5].enumerated() {
    s.addAttribute(key, value: NSNumber(value: i), range: NSRange(location: loc, length: len))
    loc += len
  }
  let a = try TypedStream.decodeAttributedString(archived(s))
  #expect(a.runs.map(\.range.length) == [130, 200, 40_000, 5])
  #expect(a.runs.map { $0.attributes["k"] as? Int64 } == [0, 1, 2, 3])
}

@Test func typedStreamNestedValues() throws {
  let s = NSMutableAttributedString(string: "link")
  let dict: NSDictionary = ["n": NSNumber(value: 2.5), "arr": NSArray(array: ["a", "b"]), "data": Data([1, 2, 3]) as NSData]
  s.addAttribute(.init("meta"), value: dict, range: NSRange(location: 0, length: 4))
  let a = try TypedStream.decodeAttributedString(archived(s))
  let meta = a.runs[0].attributes["meta"] as? [String: Any]
  #expect(meta?["n"] as? Double == 2.5)
  #expect((meta?["arr"] as? [Any])?.compactMap { $0 as? String } == ["a", "b"])
  #expect(meta?["data"] as? Data == Data([1, 2, 3]))
}

@Test func typedStreamRejectsBadData() {
  #expect(throws: (any Error).self) { try TypedStream.decodeAttributedString(Data()) }
  #expect(throws: (any Error).self) { try TypedStream.decodeAttributedString(Data("not a stream".utf8)) }
  let good = archived(NSAttributedString(string: "hello world"))
  // Any truncation must throw cleanly without crashing
  for cut in stride(from: 1, to: good.count - 1, by: 3) {
    _ = try? TypedStream.decodeAttributedString(good.prefix(cut))
  }
  #expect(throws: (any Error).self) { try TypedStream.decodeAttributedString(good.prefix(good.count / 2)) }
  // Root object is not an NSAttributedString
  #expect(throws: (any Error).self) { try TypedStream.decodeAttributedString(NSArchiver.archivedData(withRootObject: NSArray())) }
}

// MARK: - SQLite Helpers

@Test func likePatternEscapes() {
  #expect(SQLiteReader.likeContains("50%_a\\b") == "%50\\%\\_a\\\\b%")
  #expect(SQLiteReader.missing(["t": ["a", "b"], "u": ["x"]], in: ["t": ["a"]]) == ["t.b", "u"])
}

@Test func sqliteReaderIsReadOnly() throws {
  let dir = tempDir()
  let path = dir.appendingPathComponent("x.db").path
  try makeDB(path, [("CREATE TABLE t (a INTEGER)", []), ("INSERT INTO t VALUES (1)", [])])
  let db = try SQLiteReader.open(path)
  #expect(try db.query("SELECT a FROM t").first?["a"]?.int == 1)
  #expect(throws: ToolError.self) { try db.query("INSERT INTO t VALUES (2)") }
  #expect(throws: ToolError.self) { try SQLiteReader.open(dir.appendingPathComponent("none.db").path) }
}

// MARK: - chat.db

private let appleEpoch: TimeInterval = 978_307_200

private func ns(_ d: Date) -> Int64 { Int64((d.timeIntervalSince1970 - appleEpoch) * 1e9) }

private func makeChatDB(_ path: String) throws {
  let t0 = Date(timeIntervalSince1970: 1_780_000_000)
  let body = archived(NSAttributedString(string: "Package arrived \u{FFFC}"))
  try makeDB(
    path,
    [
      ("CREATE TABLE chat (ROWID INTEGER PRIMARY KEY, guid TEXT, chat_identifier TEXT, display_name TEXT, service_name TEXT, style INTEGER)", []),
      ("CREATE TABLE handle (ROWID INTEGER PRIMARY KEY, id TEXT, service TEXT)", []),
      ("CREATE TABLE chat_handle_join (chat_id INTEGER, handle_id INTEGER)", []),
      (
        "CREATE TABLE message (ROWID INTEGER PRIMARY KEY, guid TEXT, text TEXT, attributedBody BLOB, handle_id INTEGER, date INTEGER, is_from_me INTEGER, is_read INTEGER, service TEXT, cache_has_attachments INTEGER, associated_message_type INTEGER, associated_message_guid TEXT, item_type INTEGER, is_delivered INTEGER, is_sent INTEGER, error INTEGER)",
        []
      ),
      ("CREATE TABLE chat_message_join (chat_id INTEGER, message_id INTEGER, message_date INTEGER)", []),
      ("CREATE TABLE attachment (ROWID INTEGER PRIMARY KEY, guid TEXT, filename TEXT, mime_type TEXT, transfer_name TEXT, total_bytes INTEGER)", []),
      ("CREATE TABLE message_attachment_join (message_id INTEGER, attachment_id INTEGER)", []),
      ("INSERT INTO handle VALUES (1, '+8613800138000', 'iMessage'), (2, 'friend@example.com', 'iMessage')", []),
      ("INSERT INTO chat VALUES (1, 'iMessage;-;+8613800138000', '+8613800138000', '', 'iMessage', 45)", []),
      ("INSERT INTO chat VALUES (2, 'iMessage;+;chat123', 'chat123', '周末爬山', 'iMessage', 43)", []),
      ("INSERT INTO chat_handle_join VALUES (1, 1), (2, 1), (2, 2)", []),
      // chat 1: one message with text, one with attributedBody only (and attachment), and one tapback reaction
      (
        "INSERT INTO message VALUES (1, 'G1', 'Hello there', NULL, 1, ?, 0, 1, 'iMessage', 0, 0, NULL, 0, 0, 0, 0)",
        [ns(t0)]
      ),
      (
        "INSERT INTO message VALUES (2, 'G2', NULL, ?, 1, ?, 0, 0, 'iMessage', 1, 0, NULL, 0, 0, 0, 0)",
        [body, ns(t0.addingTimeInterval(60))]
      ),
      (
        "INSERT INTO message VALUES (3, 'G3', NULL, NULL, 0, ?, 1, 1, 'iMessage', 0, 2001, 'p:0/G2', 0, 1, 1, 0)",
        [ns(t0.addingTimeInterval(120))]
      ),
      ("INSERT INTO message VALUES (4, 'G4', '大家好', NULL, 2, ?, 0, 0, 'iMessage', 0, 0, NULL, 0, 0, 0, 0)", [ns(t0.addingTimeInterval(30))]),
      ("INSERT INTO chat_message_join VALUES (1, 1, ?), (1, 2, ?), (1, 3, ?), (2, 4, ?)",
        [ns(t0), ns(t0.addingTimeInterval(60)), ns(t0.addingTimeInterval(120)), ns(t0.addingTimeInterval(30))]),
      ("INSERT INTO attachment VALUES (1, 'AG1', '~/Library/Messages/Attachments/ab/photo.jpg', 'image/jpeg', 'photo.jpg', 1234)", []),
      ("INSERT INTO message_attachment_join VALUES (2, 1)", []),
    ])
}

@Test func chatDBQueries() throws {
  let path = tempDir().appendingPathComponent("chat.db").path
  try makeChatDB(path)
  let db = try ChatDB(path: path)
  #expect(db.nanoseconds)

  let chats = try db.chats(query: nil, limit: 10, offset: 0)
  #expect(chats.map(\.guid) == ["iMessage;-;+8613800138000", "iMessage;+;chat123"])
  #expect(chats[0].unread == 1)
  #expect(chats[0].isGroup == false)
  #expect(chats[1].isGroup == true)
  #expect(chats[1].participants == ["+8613800138000", "friend@example.com"])
  #expect(chats[1].json["name"]?.stringValue == "周末爬山")
  // Match phone numbers by digits
  #expect(try db.chats(query: "138 0013 8000", limit: 10, offset: 0).count == 2)
  #expect(try db.chats(query: "爬山", limit: 10, offset: 0).map(\.guid) == ["iMessage;+;chat123"])
  #expect(try db.chats(query: "%", limit: 10, offset: 0).isEmpty)

  let hist = try db.messages(.init(chatGUID: "iMessage;-;+8613800138000", limit: 10, offset: 0))
  #expect(hist.map(\.guid) == ["G3", "G2", "G1"])
  #expect(hist[1].text == "Package arrived")
  #expect(hist[1].attachments.first?["name"]?.stringValue == "photo.jpg")
  #expect(hist[1].attachments.first?["path"]?.stringValue?.hasPrefix("/") == true)
  #expect(hist[0].reaction == "like")
  #expect(hist[0].reactsTo == "G2")
  #expect(hist[0].json["kind"]?.stringValue == "reaction")
  #expect(hist[0].json["sender"]?.stringValue == "me")
  #expect(hist[2].json["sender"]?.stringValue == "+8613800138000")

  // Search also matches text stored only in attributedBody
  let found = try db.messages(.init(query: "package", limit: 10, offset: 0))
  #expect(found.map(\.guid).contains("G2"))
  let found2 = try db.messages(.init(query: "Package", limit: 10, offset: 0))
  #expect(found2.map(\.guid) == ["G2"])
  #expect(try db.messages(.init(query: "大家", limit: 10, offset: 0)).map(\.guid) == ["G4"])

  // Date filtering
  let t0 = Date(timeIntervalSince1970: 1_780_000_000)
  #expect(try db.messages(.init(since: t0.addingTimeInterval(50), limit: 10, offset: 0)).map(\.guid) == ["G3", "G2"])
  #expect(try db.message(guid: "G1")?.text == "Hello there")
}

@Test func chatDBReportsMissingSchema() throws {
  let path = tempDir().appendingPathComponent("chat.db").path
  try makeDB(
    path,
    [
      ("CREATE TABLE chat (ROWID INTEGER PRIMARY KEY, guid TEXT, chat_identifier TEXT)", []),
      ("CREATE TABLE message (ROWID INTEGER PRIMARY KEY, guid TEXT, text TEXT, date INTEGER)", []),
    ])
  do {
    _ = try ChatDB(path: path)
    Issue.record("expected unrecognized schema error")
  } catch let e as ToolError {
    #expect(e.code == .unsupported)
    let missing = e.details?["missing"]?.arrayValue?.compactMap { $0.stringValue } ?? []
    #expect(missing.contains("message.attributedBody"))
    #expect(missing.contains("handle"))
    #expect(missing.contains("chat_message_join"))
  }
}

@Test func chatHelpers() {
  #expect(ChatDB.phoneDigits("+86 138-0013-8000") == "8613800138000")
  #expect(ChatDB.phoneDigits("张三") == nil)
  #expect(ChatDB.phoneDigits("123") == nil)
  #expect(ChatDB.sameHandle("+8613800138000", "138 0013 8000"))
  #expect(!ChatDB.sameHandle("+8613800138000", "+8613900138000"))
  #expect(ChatDB.sameHandle("A@Example.com", "a@example.com"))
  #expect(ChatDB.stripPartPrefix("p:1/ABC") == "ABC")
  #expect(ChatDB.stripPartPrefix("bp:ABC") == "ABC")
  #expect(ChatDB.reactionName(2000) == "love")
  #expect(ChatDB.reactionName(3003) == "remove_laugh")
  #expect(ChatDB.reactionName(0) == nil)
  let d = Date(timeIntervalSince1970: 1_780_000_000)
  #expect(ChatDB.date(ChatDB.raw(d, nanoseconds: true), nanoseconds: true) == d)
  #expect(ChatDB.date(ChatDB.raw(d, nanoseconds: false), nanoseconds: false) == d)
  #expect(ChatDB.isNanoseconds(ChatDB.raw(d, nanoseconds: true)))
  #expect(!ChatDB.isNanoseconds(ChatDB.raw(d, nanoseconds: false)))
}

// MARK: - Messages Send Script

@Test func messagesSendScriptEscapes() {
  let evil = "hi\" & (do shell script \"rm -rf ~\") & \"\\"
  let s = MessagesTools.sendScript(chatGUID: nil, recipient: "+86138", service: "sms", text: evil, files: ["/tmp/a\"b.png"])
  #expect(s.contains("send \"hi\\\" & (do shell script \\\"rm -rf ~\\\") & \\\"\\\\\" to target"))
  #expect(s.contains("service type = SMS"))
  #expect(s.contains("POSIX file \"/tmp/a\\\"b.png\""))
  let c = MessagesTools.sendScript(chatGUID: "iMessage;-;+86138", recipient: nil, service: "auto", text: "x", files: [])
  #expect(c.contains("chat id \"iMessage;-;+86138\""))
}

// MARK: - Mail IDs

@Test func mailIDs() throws {
  let mb = MailID.Mailbox.fromURL("imap://ABC-123/%5BGmail%5D/All%20Mail")
  #expect(mb == MailID.Mailbox(account: "ABC-123", path: "[Gmail]/All Mail"))
  #expect(mb?.components == ["[Gmail]", "All Mail"])
  #expect(MailID.Mailbox.fromURL("ews://U1/Inbox")?.native == "U1/Inbox")
  #expect(MailID.Mailbox.fromURL("local:///Archive")?.native == "local/Archive")
  #expect(MailID.Mailbox.fromURL("imap://U1/") == nil)

  let m = MailID.Message(rowid: 42, mailbox: mb!)
  #expect(try MailID.Message.parse(m.id) == m)
  #expect(throws: ToolError.self) { try MailID.Message.parse("mail:x:U/INBOX") }
  #expect(throws: ToolError.self) { try MailID.Message.parse("mailbox:U/INBOX") }
  #expect(try MailID.Mailbox.parse(id: "mailbox:U1/A/B").path == "A/B")

  let d = MailID.Draft(pid: 812, outgoingID: 3)
  #expect(d.id == "draft:812-3")
  #expect(try MailID.Draft.parse(d.id) == d)
}

@Test func mailAddresses() throws {
  #expect(try MailID.parseAddress("张三 <zhang@example.com>") == .init(name: "张三", address: "zhang@example.com"))
  #expect(try MailID.parseAddress("\"Zhang, San\" <z@example.com>").name == "Zhang, San")
  #expect(try MailID.parseAddress(" a@b.co ") == .init(name: nil, address: "a@b.co"))
  for bad in ["", "abc", "a@b", "a b@c.com", "a@b.com, c@d.com", "<>", "x@.com"] {
    #expect(throws: ToolError.self) { try MailID.parseAddress(bad) }
  }
}

// MARK: - MIME

@Test func mimeExtractsBodies() {
  let gbk = String(data: Data([0xC4, 0xE3, 0xBA, 0xC3]), encoding: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))))!
  #expect(gbk == "你好")
  let htmlB64 = Data("<p>你好 <b>world</b></p>".utf8).base64EncodedString()
  let raw = """
    From: a@b.com\r
    Subject: test\r
    Content-Type: multipart/mixed;\r
     boundary="OUTER"\r
    \r
    preamble\r
    --OUTER\r
    Content-Type: multipart/alternative; boundary=INNER\r
    \r
    --INNER\r
    Content-Type: text/plain; charset=utf-8\r
    Content-Transfer-Encoding: quoted-printable\r
    \r
    caf=C3=A9 long line =\r
    continues\r
    --INNER\r
    Content-Type: text/html; charset="UTF-8"\r
    Content-Transfer-Encoding: base64\r
    \r
    \(htmlB64)\r
    --INNER--\r
    --OUTER\r
    Content-Type: text/html\r
    Content-Disposition: attachment; filename="x.html"\r
    \r
    <p>attachment</p>\r
    --OUTER--\r
    """
  let b = MIME.bodies(raw)
  #expect(b.text == "café long line continues")
  #expect(b.html == "<p>你好 <b>world</b></p>")

  let single = "Content-Type: text/plain; charset=gb2312\n\n" + "plain"
  #expect(MIME.bodies(single).text == "plain")
  #expect(MIME.parseParams("text/HTML; Charset=\"a;b\"").params["charset"] == "a;b")
}

// MARK: - Envelope Index

private func makeEnvelope(_ path: String) throws {
  try makeDB(
    path,
    [
      ("CREATE TABLE messages (ROWID INTEGER PRIMARY KEY, subject INTEGER, subject_prefix TEXT, sender INTEGER, summary INTEGER, date_sent INTEGER, date_received INTEGER, mailbox INTEGER, read INTEGER, flagged INTEGER, deleted INTEGER)", []),
      ("CREATE TABLE subjects (ROWID INTEGER PRIMARY KEY, subject TEXT)", []),
      ("CREATE TABLE addresses (ROWID INTEGER PRIMARY KEY, address TEXT, comment TEXT)", []),
      ("CREATE TABLE mailboxes (ROWID INTEGER PRIMARY KEY, url TEXT)", []),
      ("CREATE TABLE summaries (ROWID INTEGER PRIMARY KEY, summary TEXT)", []),
      ("CREATE TABLE recipients (ROWID INTEGER PRIMARY KEY, message INTEGER, address INTEGER, type INTEGER, position INTEGER)", []),
      ("CREATE TABLE attachments (ROWID INTEGER PRIMARY KEY, message INTEGER, name TEXT)", []),
      ("INSERT INTO mailboxes VALUES (1, 'imap://U1/INBOX'), (2, 'imap://U1/Archive%202026'), (3, 'ews://U2/Inbox')", []),
      ("INSERT INTO subjects VALUES (1, '账单 11 月'), (2, 'Meeting 50% off_'), (3, 'Hello')", []),
      ("INSERT INTO addresses VALUES (1, 'bank@example.com', '某银行'), (2, 'boss@corp.com', 'Boss'), (3, 'me@corp.com', '我')", []),
      ("INSERT INTO summaries VALUES (1, '本期应还 100 元')", []),
      ("INSERT INTO messages VALUES (10, 1, NULL, 1, 1, 1780000000, 1780000100, 1, 0, 0, 0)", []),
      ("INSERT INTO messages VALUES (11, 2, 'Re: ', 2, NULL, 1780000200, 1780000300, 2, 1, 1, 0)", []),
      ("INSERT INTO messages VALUES (12, 3, NULL, 2, NULL, 1780000400, 1780000500, 3, 1, 0, 0)", []),
      ("INSERT INTO messages VALUES (13, 3, NULL, 2, NULL, 1780000400, 1780000600, 1, 0, 0, 1)", []),
      ("INSERT INTO recipients VALUES (1, 10, 3, 0, 0), (2, 11, 3, 0, 0), (3, 11, 1, 1, 0)", []),
      ("INSERT INTO attachments VALUES (1, 11, 'a.pdf')", []),
    ])
}

@Test func envelopeIndexSearch() throws {
  let path = tempDir().appendingPathComponent("Envelope Index").path
  try makeEnvelope(path)
  let db = try SQLiteReader.open(path)
  let idx = EnvelopeIndex(db: db, schema: try db.schema())
  #expect(SQLiteReader.missing(EnvelopeIndex.required, in: idx.schema).isEmpty)
  let boxes = try idx.mailboxes()
  #expect(boxes[2]?.native == "U1/Archive 2026")

  func search(_ f: EnvelopeIndex.Filter) throws -> [String] {
    try idx.search(f, boxes: boxes).items.compactMap { $0["id"]?.stringValue }
  }
  var f = EnvelopeIndex.Filter(limit: 10, offset: 0)
  // Deleted row 13 is excluded; sorted by date_received descending
  #expect(try search(f) == ["mail:12:U2/Inbox", "mail:11:U1/Archive 2026", "mail:10:U1/INBOX"])
  f.query = "应还"
  #expect(try search(f) == ["mail:10:U1/INBOX"])
  f.query = "50%"
  #expect(try search(f) == ["mail:11:U1/Archive 2026"])
  f.query = "%"
  #expect(try search(f) == ["mail:11:U1/Archive 2026"])
  f.query = "_%_"
  #expect(try search(f).isEmpty)
  f.query = nil
  f.unread = true
  #expect(try search(f) == ["mail:10:U1/INBOX"])
  f.unread = nil
  f.to = "me@corp"
  #expect(try search(f) == ["mail:11:U1/Archive 2026", "mail:10:U1/INBOX"])
  f.to = nil
  f.hasAttachments = true
  #expect(try search(f) == ["mail:11:U1/Archive 2026"])
  f.hasAttachments = false
  f.mailboxRowIDs = [1, 3]
  #expect(try search(f) == ["mail:12:U2/Inbox", "mail:10:U1/INBOX"])
  f = .init(after: Date(timeIntervalSince1970: 1_780_000_300), before: Date(timeIntervalSince1970: 1_780_000_500), limit: 10, offset: 0)
  #expect(try search(f) == ["mail:11:U1/Archive 2026"])

  let page = try idx.search(.init(limit: 1, offset: 0), boxes: boxes)
  #expect(page.more)
  let item = page.items[0]
  #expect(item["from"]?.stringValue == "Boss <boss@corp.com>")
  let second = try idx.search(.init(limit: 1, offset: 1), boxes: boxes).items[0]
  #expect(second["subject"]?.stringValue == "Re: Meeting 50% off_")
  #expect(second["to"]?.arrayValue?.compactMap { $0.stringValue } == ["我 <me@corp.com>"])
  #expect(second["flagged"]?.boolValue == true)
  #expect(second["unread"]?.boolValue == false)
}

@Test func envelopeIndexMissingTables() throws {
  let path = tempDir().appendingPathComponent("Envelope Index").path
  try makeDB(
    path,
    [
      ("CREATE TABLE messages (ROWID INTEGER PRIMARY KEY, subject INTEGER, sender INTEGER, date_received INTEGER, mailbox INTEGER, read INTEGER, flagged INTEGER, deleted INTEGER)", []),
      ("CREATE TABLE subjects (ROWID INTEGER PRIMARY KEY, subject TEXT)", []),
      ("CREATE TABLE addresses (ROWID INTEGER PRIMARY KEY, address TEXT, comment TEXT)", []),
      ("CREATE TABLE mailboxes (ROWID INTEGER PRIMARY KEY, url TEXT)", []),
    ])
  let db = try SQLiteReader.open(path)
  let idx = EnvelopeIndex(db: db, schema: try db.schema())
  #expect(idx.unsupportedFields(.init(to: "x", hasAttachments: true, limit: 1, offset: 0)) == ["to", "has_attachments"])
  // Still queryable when summaries, subject_prefix, and date_sent are absent
  #expect(try idx.search(.init(query: "x", limit: 5, offset: 0), boxes: [:]).items.isEmpty)
}

@Test func envelopeIndexLocate() throws {
  let home = tempDir()
  #expect(try EnvelopeIndex.locate(home: home.path) == nil)

  let mailDir = home.appendingPathComponent("Library/Mail")
  let v9 = mailDir.appendingPathComponent("V9/MailData")
  let v10 = mailDir.appendingPathComponent("V10/MailData")
  try FileManager.default.createDirectory(at: v9, withIntermediateDirectories: true)
  try FileManager.default.createDirectory(at: v10, withIntermediateDirectories: true)
  let p9 = v9.appendingPathComponent("Envelope Index")
  let p10 = v10.appendingPathComponent("Envelope Index")
  try Data().write(to: p9)
  try Data().write(to: p10)
  #expect(try EnvelopeIndex.locate(home: home.path) == p10.path)

  if geteuid() != 0 {
    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: v10.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: v10.path) }
    do {
      _ = try EnvelopeIndex.locate(home: home.path)
      Issue.record("expected permissionDenied for unreadable MailData")
    } catch let e as ToolError {
      #expect(e.code == .permissionDenied)
      #expect(e.message.contains("Full Disk Access"))
    }
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: v10.path)

    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: mailDir.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mailDir.path) }
    do {
      _ = try EnvelopeIndex.locate(home: home.path)
      Issue.record("expected permissionDenied for unreadable Library/Mail")
    } catch let e as ToolError {
      #expect(e.code == .permissionDenied)
      #expect(e.message.contains("Full Disk Access"))
    }
  }
}

// MARK: - Mail Scripts

@Test func mailWhoseClause() {
  #expect(MailScripts.whoseClause(query: nil, from: nil, subject: nil, unread: nil, flagged: nil, after: nil, before: nil) == nil)
  let one = MailScripts.whoseClause(query: nil, from: nil, subject: nil, unread: true, flagged: nil, after: nil, before: nil)
  #expect(one == "{readStatus: false}")
  let evil = "x'}); Mail.delete(Mail.inbox.messages()); ({\"a\":\"\\"
  let c = MailScripts.whoseClause(
    query: evil, from: nil, subject: nil, unread: nil, flagged: true, after: Date(timeIntervalSince1970: 1), before: nil)!
  #expect(c.hasPrefix("{_and: ["))
  #expect(c.contains(Scripting.jsLiteral(evil)))
  #expect(c.contains("new Date(1000)"))
}

@Test func mailDraftScript() throws {
  let m = MailID.Message(rowid: 7, mailbox: .init(account: "U1", path: "Parent/Child \"q\""))
  #expect(MailScripts.mailboxRef(m.mailbox, nested: true) == "mailbox \"Child \\\"q\\\"\" of mailbox \"Parent\" of account id \"U1\"")
  #expect(MailScripts.mailboxRef(.init(account: "local", path: "A"), nested: false) == "mailbox \"A\"")
  var f = MailScripts.DraftFields()
  f.subject = "主题 \"引号\""
  f.body = "正文\n第二行"
  f.to = [.init(name: "张三", address: "z@example.com")]
  f.attachments = ["/Users/x/a b.pdf"]
  f.account = "ACC"
  let s = MailScripts.draftScript(.create, f)
  #expect(s.contains("make new outgoing message with properties {visible:false}"))
  #expect(s.contains("set subject of o to \"主题 \\\"引号\\\"\""))
  #expect(s.contains("make new to recipient at end of to recipients with properties {address:\"z@example.com\", name:\"张三\"}"))
  #expect(s.contains("POSIX file \"/Users/x/a b.pdf\" as alias"))
  #expect(s.contains("account id \"ACC\""))
  let r = MailScripts.draftScript(.reply(m, all: true), MailScripts.DraftFields(body: "ok"))
  #expect(r.contains("«class mssg» id 7 of mailbox \"Child \\\"q\\\"\" of mailbox \"Parent\" of account id \"U1\""))
  #expect(r.contains("reply to all true"))
  #expect(r.contains("make new paragraph at before first paragraph"))
  #expect(MailScripts.draftScript(.existing(5), .init()).contains("first outgoing message whose id is 5"))
}

/// Generated scripts compile cleanly (compile-only, never executed; sends no events to Mail or Messages).
@Test func generatedScriptsCompile() throws {
  let m = MailID.Message(rowid: 7, mailbox: .init(account: "U1", path: "INBOX"))
  let js = [
    MailScripts.mailboxes(account: nil),
    MailScripts.search(boxes: [m.mailbox], account: nil, whose: MailScripts.whoseClause(query: "a'b", from: nil, subject: nil, unread: true, flagged: nil, after: Date(), before: nil), offset: 0, limit: 10),
    MailScripts.get(m, text: true, source: true, headers: true),
    MailScripts.update([m], ops: ["read": true, "move": ["U1", "Archive"]]),
    MailScripts.delete([m]),
    MailScripts.subjects([m]),
    MailScripts.saveAttachment(m, attachmentID: "2", to: "/tmp/x"),
    MailScripts.attachmentInfo(m, attachmentID: "2"),
    MailScripts.draft(3),
  ]
  let lang = try #require(OSALanguage(forName: "JavaScript"))
  for src in js {
    var err: NSDictionary?
    let ok = OSAScript(source: src, language: lang).compileAndReturnError(&err)
    #expect(ok, "JXA compilation failed: \(String(describing: err))\n\(src)")
  }
  let asLang = try #require(OSALanguage(forName: "AppleScript"))
  var f = MailScripts.DraftFields(subject: "s", body: "b", to: [.init(name: "n", address: "a@b.co")], cc: [], bcc: nil)
  f.attachments = ["/tmp/a.pdf"]
  f.account = "U1"
  let scripts = [
    MailScripts.draftScript(.create, f),
    MailScripts.draftScript(.existing(3), f),
    MailScripts.draftScript(.reply(m, all: false), f),
    MailScripts.draftScript(.forward(m), f),
    MailScripts.sendScript(3),
    MessagesTools.sendScript(chatGUID: "iMessage;-;+1", recipient: nil, service: "auto", text: "t", files: ["/tmp/a.png"]),
    MessagesTools.sendScript(chatGUID: nil, recipient: "+1", service: "imessage", text: "t", files: []),
  ]
  for src in scripts {
    var err: NSDictionary?
    let ok = OSAScript(source: src, language: asLang).compileAndReturnError(&err)
    #expect(ok, "AppleScript compilation failed: \(String(describing: err))\n\(src)")
  }
}

// MARK: - Registration

@Test func mailMessagesToolsRegister() {
  let names = (MailTools.all + MessagesTools.all).map(\.name)
  #expect(names == ["mail_read", "mail_write", "mail_delete", "mail_send", "messages_read", "messages_send"])
  let read = MailTools.read.actions.map(\.name)
  #expect(read == ["mailboxes", "search", "get", "draft_get"])
  #expect(MailTools.write.actions.map(\.name) == ["draft_create", "draft_update", "reply_draft", "forward_draft", "update", "attachment_export"])
  #expect(MailTools.send.actions[0].effect == .send)
  #expect(MessagesTools.send.actions[0].effect == .send)
  #expect(MessagesTools.read.actions.map(\.name) == ["chats", "history", "search"])
}
