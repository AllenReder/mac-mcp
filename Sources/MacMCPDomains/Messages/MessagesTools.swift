import AppKit
import Foundation
import MacMCPCore

/// messages_read / messages_send.
///
/// Reads open ~/Library/Messages/chat.db read-only (requires Full Disk Access); sending uses Messages AppleScript.
enum MessagesTools {
  static var all: [ToolSpec] { [read, send] }

  static let bundleID = "com.apple.MobileSMS"

  static func openDB() throws -> ChatDB { try ChatDB() }

  static func chatGUID(_ id: String) throws -> String { try TypedID.native(id, kind: "chat") }

  static func project(_ j: JSON, _ fields: [String]?) -> JSON {
    guard let fields, case .object(let o) = j else { return j }
    return .object(o.filter { $0.key == "id" || fields.contains($0.key) })
  }

  /// Attaches top-level warnings to a receipt result.
  static func receiptResult(_ receipt: JSON, warnings: [String], summary: String) -> ToolResult {
    var r = ToolResult.receipt(receipt, summary: summary)
    if !warnings.isEmpty { r.structured = r.structured.merging(["warnings": .array(warnings.map { .string($0) })]) }
    return r
  }

  static func decodeWarnings(_ ms: [ChatDB.Message]) -> [String] {
    let n = ms.filter { $0.decodeError != nil }.count
    return n == 0 ? [] : ["Failed to decode attributedBody for \(n) message(s); text is empty (see decode_error)"]
  }

  // MARK: - messages_read

  static let messageFields = [
    "id", "chat_id", "from_me", "sender", "text", "decode_error", "date", "service",
    "read", "read_at", "delivered", "error", "reaction", "reacts_to", "reply_to",
    "kind", "edited", "unsent", "attachments",
  ]

  static let read = ToolSpec(
    name: "messages_read", title: "Read Messages",
    description: "Read chat.db read-only (requires FDA). Participants are raw phone/email handles.",
    group: "comms", annotation: .R,
    params: [
      Param("query", .string, "chats: name/phone/email; search: text"),
      Param("chat_id", .string, "chat:..."),
      .dateTime("since"),
      .dateTime("before"),
      .fields(messageFields), .limit, .cursor,
    ],
    actions: [
      ActionSpec(
        "chats", "List chats (recent first)", optional: ["query", "limit", "cursor"], effect: .read,
        permissions: [.fullDiskAccess],
        example: #"{"action":"chats","query":"555"}"#
      ) { args, _ in
        let db = try openDB()
        let p = try args.page()
        let rows = try db.chats(query: try args.string("query"), limit: p.limit + 1, offset: p.offset)
        let page = Array(rows.prefix(p.limit))
        let next = rows.count > p.limit ? Pagination.encode(p.offset + p.limit) : nil
        return .items(page.map(\.json), next: next)
      },
      ActionSpec(
        "history", "Chat history (newest first)", required: ["chat_id"],
        optional: ["since", "before", "fields", "limit", "cursor"], effect: .read, permissions: [.fullDiskAccess],
        example: #"{"action":"history","chat_id":"chat:iMessage;-;+15550100000","limit":20}"#
      ) { args, _ in
        let db = try openDB()
        let guid = try chatGUID(try args.requiredString("chat_id"))
        guard try db.chat(guid: guid) != nil else { throw ToolError.notFound("chat \(guid)") }
        let p = try args.page()
        let f = ChatDB.MessageFilter(
          chatGUID: guid, since: try args.date("since")?.date, before: try args.date("before")?.date,
          limit: p.limit + 1, offset: p.offset)
        let rows = try db.messages(f)
        let page = Array(rows.prefix(p.limit))
        let next = rows.count > p.limit ? Pagination.encode(p.offset + p.limit) : nil
        let fields = try args.stringArray("fields")
        return .items(page.map { project($0.json, fields) }, next: next, warnings: decodeWarnings(page))
      },
      ActionSpec(
        "search", "Search text (newest first)", required: ["query"], optional: ["chat_id", "since", "fields", "limit", "cursor"],
        effect: .read, permissions: [.fullDiskAccess],
        example: #"{"action":"search","query":"package","since":"2026-11-01"}"#
      ) { args, _ in
        let db = try openDB()
        let q = try args.requiredString("query")
        let guid = try args.string("chat_id").map(chatGUID)
        let p = try args.page()
        // SQL only pre-filters by bytes and exact matching runs after decoding; cursor tracks the pre-filtered offset, so a page may return fewer than `limit` items.
        let f = ChatDB.MessageFilter(
          chatGUID: guid, since: try args.date("since")?.date, query: q, limit: p.limit + 1, offset: p.offset)
        let rows = try db.messages(f)
        let page = Array(rows.prefix(p.limit))
        let next = rows.count > p.limit ? Pagination.encode(p.offset + p.limit) : nil
        let matched = page.filter { m in
          guard let t = m.text else { return false }
          return t.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
        let fields = try args.stringArray("fields")
        var warnings = decodeWarnings(page)
        if q.lowercased() != q.uppercased() {
          warnings.append("Messages stored only in attributedBody are pre-filtered by exact, lowercase, uppercase, and capitalized forms; other mixed-case variants may be missed")
        }
        return .items(matched.map { project($0.json, fields) }, next: next, warnings: warnings)
      },
    ])

  // MARK: - messages_send

  /// Builds the AppleScript to send to a chat by GUID or to a participant on a specific service.
  static func sendScript(chatGUID: String?, recipient: String?, service: String, text: String?, files: [String])
    -> String
  {
    var s = "tell application id \(Scripting.quote(bundleID))\n"
    if let chatGUID {
      s += "  set target to chat id \(Scripting.quote(chatGUID))\n"
    } else if let recipient {
      let svc = service == "sms" ? "SMS" : "iMessage"
      s += "  set svc to 1st account whose service type = \(svc)\n"
      s += "  set target to participant \(Scripting.quote(recipient)) of svc\n"
    }
    if let text, !text.isEmpty { s += "  send \(Scripting.quote(text)) to target\n" }
    for f in files { s += "  send (POSIX file \(Scripting.quote(f))) to target\n" }
    s += "end tell\n"
    return s
  }

  /// Formats the target description for the confirmation dialog, including chat name and participants when chat.db is readable.
  static func describeTarget(_ args: Args) -> String {
    if let id = try? args.string("chat_id") {
      let guid = (try? chatGUID(id)) ?? id
      if let db = try? openDB(), let c = try? db.chat(guid: guid) {
        let who = c.participants.joined(separator: ", ")
        let name = (c.name?.isEmpty == false) ? " \"\(c.name!)\"" : ""
        return "chat\(name) (\(who.isEmpty ? guid : who))"
      }
      return "chat \(guid)"
    }
    let r = (try? args.string("recipient")) ?? "?"
    let svc = (try? args.string("service")) ?? "auto"
    return "\(r) (\(svc == "sms" ? "SMS" : svc == "imessage" ? "iMessage" : "auto service"))"
  }

  /// Polls chat.db for the just-sent message for up to ~3 seconds; returns nil without Full Disk Access.
  static func findSent(chatGUID: String?, recipient: String?, since: Date) async -> ChatDB.Message? {
    for _ in 0..<6 {
      try? await Task.sleep(for: .milliseconds(500))
      guard let db = try? openDB() else { return nil }
      var guid = chatGUID
      if guid == nil, let recipient, let c = try? db.chats(query: nil, limit: 200, offset: 0).first(where: {
        $0.isGroup != true && $0.participants.contains { ChatDB.sameHandle($0, recipient) }
      }) {
        guid = c.guid
      }
      guard let guid else { continue }
      let f = ChatDB.MessageFilter(chatGUID: guid, since: since.addingTimeInterval(-2), fromMe: true, limit: 5, offset: 0)
      if let m = try? db.messages(f).first { return m }
    }
    return nil
  }

  static let send = ToolSpec(
    name: "messages_send", title: "Send Messages",
    description: "Send iMessage/SMS externally (confirms by default).",
    group: "comms", annotation: .W,
    params: [
      Param("chat_id", .string, "chat:..."),
      Param("recipient", .string, "Phone or email"),
      Param("text", .string),
      Param("attachment_paths", .array(.string), "File paths"),
      Param("service", .enumeration(["auto", "imessage", "sms"]), "Recipient only (default auto)"),
      .requestID,
    ],
    actions: [
      ActionSpec(
        "", "Send a message", required: ["chat_id|recipient", "text|attachment_paths"],
        optional: ["service", "request_id"], exclusive: [["chat_id", "recipient"], ["chat_id", "service"]],
        effect: .send, recoverable: false,
        confirm: .when { args, _ in
          var msg = "Send via Messages to " + describeTarget(args) + ":"
          if let t = try args.string("text") { msg += "\n\n" + (t.count > 500 ? String(t.prefix(500)) + "…" : t) }
          if let files = try args.stringArray("attachment_paths"), !files.isEmpty {
            msg += "\n\nAttachments:\n" + files.map { "· " + $0 }.joined(separator: "\n")
          }
          return msg
        },
        permissions: [.automation(bundleID)],
        example: #"{"recipient":"+15550100000","text":"I'm here"}"#,
        availability: { .unverified("AppleScript sending has not been tested locally yet (new numbers and attachments)") }
      ) { args, ctx in
        try await ctx.idempotent(args) {
          var chat = try args.string("chat_id").map(chatGUID)
          let recipient = try args.string("recipient")
          let service = try args.string("service") ?? "auto"
          let text = try args.string("text")
          let files = try Paths.resolveAll(try args.stringArray("attachment_paths") ?? [], config: ctx.config).map(\.path)
          if let text, text.isEmpty, files.isEmpty { throw ToolError.invalid("text is empty and no attachments were provided") }
          var warnings: [String] = []
          if let recipient, recipient.trimmingCharacters(in: .whitespaces).isEmpty { throw ToolError.invalid("recipient is empty") }
          // auto: reuse an existing 1-on-1 chat if found
          if let recipient, service == "auto", let db = try? openDB(),
            let c = try? db.chats(query: nil, limit: 500, offset: 0).first(where: {
              $0.isGroup != true && $0.participants.contains { ChatDB.sameHandle($0, recipient) }
            })
          {
            chat = c.guid
          }
          if !files.isEmpty {
            warnings.append("Attachments sent via AppleScript may show as \"Not Delivered\" on some macOS versions; please verify in Messages")
          }
          let script = sendScript(
            chatGUID: chat, recipient: chat == nil ? recipient : nil, service: service, text: text, files: files)
          let started = Date()
          let target: JSON = JSON.obj(["chat_id": chat.map { TypedID.make("chat", $0) }, "recipient": chat == nil ? recipient : nil])
          do {
            _ = try await Scripting.applescript(script)
          } catch let e as ToolError where e.code == .timeout {
            return .receipt(
              JSON.obj([
                "outcome": "unknown", "target": target,
                "check": JSON.obj([
                  "tool": "messages_read",
                  "arguments": chat.map { JSON.obj(["action": "history", "chat_id": TypedID.make("chat", $0), "since": started]) }
                    ?? JSON.obj(["action": "chats", "query": recipient]),
                ]),
              ]), summary: "Send timed out and outcome is unknown; do not resend immediately—check Messages first")
          }
          let sent = await findSent(chatGUID: chat, recipient: recipient, since: started)
          var outcome = "queued"
          if let sent {
            if (sent.error ?? 0) != 0 {
              outcome = "unknown"
              warnings.append("Messages recorded a send error (error \(sent.error!)); the message may not have been delivered")
            } else if sent.delivered == true || sent.sent == true {
              outcome = "sent"
            }
          } else {
            warnings.append("Could not verify this message in chat.db (Full Disk Access may not be granted); Messages accepted the send request")
          }
          var receipt: [String: JSON] = [
            "outcome": .string(outcome),
            "target": target,
          ]
          if let sent {
            receipt["message_id"] = .string(TypedID.make("imsg", sent.guid))
            if let c = sent.chatGUID { receipt["chat_id"] = .string(TypedID.make("chat", c)) }
          } else {
            let args: JSON =
              if let text, !text.isEmpty {
                JSON.obj(["action": "search", "query": String(text.prefix(30)), "since": started])
              } else if let chat {
                JSON.obj(["action": "history", "chat_id": TypedID.make("chat", chat), "since": started])
              } else {
                JSON.obj(["action": "chats", "query": recipient])
              }
            receipt["check"] = JSON.obj(["tool": "messages_read", "arguments": args])
          }
          return receiptResult(
            .object(receipt), warnings: warnings, summary: outcome == "sent" ? "Sent" : "Handed off to Messages for sending (\(outcome))")
        }
      },
    ])
}
