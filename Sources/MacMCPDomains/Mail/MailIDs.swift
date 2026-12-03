import AppKit
import Foundation
import MacMCPCore

/// Typed IDs for the Mail domain.
///
/// - Account: `maccount:<account UUID>`, or `local` for "On My Mac" mailboxes.
/// - Mailbox: `mailbox:<account>/<path>`, where path joins nested mailbox names with "/" (e.g. `mailbox:UUID/INBOX`),
///   matching Envelope Index's `mailboxes.url` (e.g. `imap://UUID/INBOX`).
/// - Message: `mail:<rowid>:<account>/<path>`. The rowid is AppleScript's `message` `id` (Envelope Index `messages.ROWID`);
///   the mailbox is included because AppleScript can only look up a message by id within a mailbox. Moving invalidates the ID.
/// - Draft: `draft:<Mail PID>-<outgoing message id>`. Outgoing message IDs are valid only for the current Mail session;
///   the PID detects stale IDs after Mail restarts (raising STALE_ID).
/// - Attachment: `mattach:<attachment id>`, used alongside its parent message ID.
enum MailID {
  struct Mailbox: Equatable {
    var account: String
    var path: String

    var native: String { "\(account)/\(path)" }
    var id: String { TypedID.make("mailbox", native) }
    var components: [String] { path.split(separator: "/", omittingEmptySubsequences: true).map(String.init) }

    static func parse(native: String) throws -> Mailbox {
      guard let slash = native.firstIndex(of: "/"), slash != native.startIndex else {
        throw ToolError.invalid("Invalid mailbox ID format: \(native)")
      }
      let path = String(native[native.index(after: slash)...])
      guard !path.isEmpty else { throw ToolError.invalid("Mailbox ID is missing a path: \(native)") }
      return Mailbox(account: String(native[..<slash]), path: path)
    }

    static func parse(id: String) throws -> Mailbox { try parse(native: try TypedID.native(id, kind: "mailbox")) }

    /// Parses an Envelope Index `mailboxes.url` (e.g. `imap://UUID/INBOX`, `ews://UUID/Inbox`, `local:///Archive`) into a `Mailbox`.
    static func fromURL(_ url: String) -> Mailbox? {
      guard let schemeEnd = url.range(of: "://") else { return nil }
      let rest = url[schemeEnd.upperBound...]
      let slash = rest.firstIndex(of: "/") ?? rest.endIndex
      var host = String(rest[..<slash])
      var path = slash < rest.endIndex ? String(rest[rest.index(after: slash)...]) : ""
      path = path.removingPercentEncoding ?? path
      if path.hasSuffix("/") { path.removeLast() }
      let scheme = url[..<schemeEnd.lowerBound].lowercased()
      if host.isEmpty || scheme == "local" { host = "local" }
      if path.hasSuffix(".mbox") { path = String(path.dropLast(5)) }
      guard !path.isEmpty else { return nil }
      return Mailbox(account: host, path: path)
    }
  }

  struct Message: Equatable {
    var rowid: Int64
    var mailbox: Mailbox

    var id: String { TypedID.make("mail", "\(rowid):\(mailbox.native)") }

    static func parse(_ id: String) throws -> Message {
      let native = try TypedID.native(id, kind: "mail")
      guard let colon = native.firstIndex(of: ":"), let rowid = Int64(native[..<colon]) else {
        throw ToolError.invalid("Invalid message ID format: \(id)")
      }
      return Message(rowid: rowid, mailbox: try Mailbox.parse(native: String(native[native.index(after: colon)...])))
    }
  }

  struct Draft: Equatable {
    var pid: Int32
    var outgoingID: Int

    var id: String { TypedID.make("draft", "\(pid)-\(outgoingID)") }

    static func parse(_ id: String) throws -> Draft {
      let native = try TypedID.native(id, kind: "draft")
      let parts = native.split(separator: "-")
      guard parts.count == 2, let pid = Int32(parts[0]), let oid = Int(parts[1]) else {
        throw ToolError.invalid("Invalid draft ID format: \(id)")
      }
      return Draft(pid: pid, outgoingID: oid)
    }
  }

  static func account(_ id: String) throws -> String { try TypedID.native(id, kind: "maccount") }

  static func attachment(_ id: String) throws -> String { try TypedID.native(id, kind: "mattach") }

  /// Current Mail process ID, or nil if Mail is not running.
  static func mailPID() -> Int32? {
    NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.mail").first?.processIdentifier
  }

  /// Verifies that the draft ID belongs to the currently running Mail process.
  static func checkDraftAlive(_ d: Draft) throws {
    guard let pid = mailPID() else {
      throw ToolError(
        .staleID, "Mail is not running; draft ID is no longer valid", fix: "If the draft was saved, check Mail's Drafts mailbox; otherwise create a new draft with draft_create")
    }
    guard pid == d.pid else {
      throw ToolError(
        .staleID, "Mail has restarted; draft ID is no longer valid", fix: "If the draft was saved, check Mail's Drafts mailbox; otherwise create a new draft with draft_create")
    }
  }

  // MARK: - Addresses

  struct Address: Equatable {
    var name: String?
    var address: String

    var display: String { name.map { "\($0) <\(address)>" } ?? address }
    var json: JSON { JSON.obj(["name": name, "address": address]) }
  }

  /// Parses "Jane Doe <a@b.com>", "\"Doe, Jane\" <a@b.com>", or "a@b.com".
  static func parseAddress(_ s: String) throws -> Address {
    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
    var name: String?
    var addr = t
    if let lt = t.lastIndex(of: "<"), t.hasSuffix(">") {
      addr = String(t[t.index(after: lt)..<t.index(before: t.endIndex)]).trimmingCharacters(in: .whitespaces)
      var n = String(t[..<lt]).trimmingCharacters(in: .whitespaces)
      if n.count >= 2, n.hasPrefix("\""), n.hasSuffix("\"") { n = String(n.dropFirst().dropLast()) }
      name = n.isEmpty ? nil : n
    }
    let parts = addr.split(separator: "@", omittingEmptySubsequences: false)
    guard parts.count == 2, !parts[0].isEmpty, parts[1].contains("."), !parts[1].hasPrefix("."), !parts[1].hasSuffix("."),
      !addr.contains(where: { $0.isWhitespace || $0 == "<" || $0 == ">" || $0 == "," || $0 == ";" })
    else {
      throw ToolError.invalid("Invalid email address: \(s)")
    }
    return Address(name: name, address: addr)
  }

  static func parseAddresses(_ list: [String]?) throws -> [Address]? {
    try list.map { try $0.map(parseAddress) }
  }
}
