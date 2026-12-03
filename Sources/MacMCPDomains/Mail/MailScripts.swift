import Foundation
import MacMCPCore

/// JXA and AppleScript builders for Mail. Reads use JXA (returning JSON); draft mutations use AppleScript (required for adding attachments).
/// All string parameters are embedded via `Scripting.jsLiteral` or `Scripting.quote`.
enum MailScripts {
  // MARK: - JXA

  /// Shared helpers: look up mailboxes by account/path, look up messages and drafts by ID, and build mailbox paths.
  static let prelude = """
    var Mail = Application('com.apple.mail');
    function mbxPath(mb) {
      var names = [String(mb.name())];
      var c = mb;
      for (var i = 0; i < 32; i++) {
        var p, cls;
        try { p = c.container(); if (p === null || p === undefined) break; cls = p.class(); } catch (e) { break; }
        if (cls !== 'mailbox' && cls !== 'container') break;
        var pn = String(p.name());
        if (names[0].indexOf(pn + '/') !== 0) names.unshift(pn);
        c = p;
      }
      return names.join('/');
    }
    function acctOf(mb) { try { var a = mb.account(); return a ? String(a.id()) : 'local'; } catch (e) { return 'local'; } }
    function rootOf(acct) { return acct === 'local' ? Mail : Mail.accounts.byId(acct); }
    function mbxOf(acct, path) {
      var r = rootOf(acct);
      var parts = path.split('/');
      try { var m = r; for (var i = 0; i < parts.length; i++) m = m.mailboxes.byName(parts[i]); m.name(); return m; } catch (e) {}
      var m2 = r.mailboxes.byName(path); m2.name(); return m2;
    }
    function msgOf(acct, path, rowid) { var m = mbxOf(acct, path).messages.byId(rowid); m.id(); return m; }
    function draftOf(n) {
      try { var o = Mail.outgoingMessages.byId(n); o.id(); return o; } catch (e) {}
      var a = Mail.outgoingMessages.whose({id: n})();
      if (a.length) return a[0];
      throw new Error('NOT_FOUND: draft ' + n);
    }
    function ms(d) { try { return d ? d.getTime() : null; } catch (e) { return null; } }
    function safe(f) { try { return f(); } catch (e) { return null; } }
    function errInfo(e) {
      var n = e && e.errorNumber;
      var msg = String((e && e.message) || e);
      var code = (n === -1728 || n === -1719 || msg.indexOf('NOT_FOUND') === 0) ? 'NOT_FOUND' : 'APP_ERROR';
      return {ok: false, code: code, message: msg};
    }
    function rcpts(list) { return safe(function () { return list().map(function (r) { return {address: String(r.address()), name: safe(function () { return r.name(); })}; }); }) || []; }

    """

  static func js(_ body: String) -> String { prelude + body }

  /// Lists accounts and their mailbox trees.
  static func mailboxes(account: String?) -> String {
    js(
      """
      var want = \(Scripting.jsLiteral(account.map { JSON.string($0) } ?? .null));
      function boxes(list) {
        return list.map(function (mb) {
          return {name: String(mb.name()), path: mbxPath(mb), unread: safe(function () { return mb.unreadCount(); })};
        });
      }
      var out = [];
      var accts = Mail.accounts();
      for (var i = 0; i < accts.length; i++) {
        var a = accts[i];
        var id = String(a.id());
        if (want && want !== id) continue;
        out.push({id: id, name: safe(function () { return a.name(); }), type: safe(function () { return String(a.accountType()); }),
          emails: safe(function () { return a.emailAddresses(); }), enabled: safe(function () { return a.enabled(); }),
          mailboxes: boxes(a.mailboxes())});
      }
      if (!want || want === 'local') {
        var local = safe(function () { return Mail.mailboxes(); }) || [];
        if (local.length) out.push({id: 'local', name: 'On My Mac', type: 'local', mailboxes: boxes(local)});
      }
      JSON.stringify(out);
      """)
  }

  /// Builds a JXA `whose` filter clause; returns nil when no filters are set.
  static func whoseClause(
    query: String?, from: String?, subject: String?, unread: Bool?, flagged: Bool?, after: Date?, before: Date?
  ) -> String? {
    var parts: [String] = []
    func lit(_ s: String) -> String { Scripting.jsLiteral(s) }
    if let q = query, !q.isEmpty {
      parts.append("{_or: [{subject: {_contains: \(lit(q))}}, {sender: {_contains: \(lit(q))}}]}")
    }
    if let f = from, !f.isEmpty { parts.append("{sender: {_contains: \(lit(f))}}") }
    if let s = subject, !s.isEmpty { parts.append("{subject: {_contains: \(lit(s))}}") }
    if let u = unread { parts.append("{readStatus: \(u ? "false" : "true")}") }
    if let f = flagged { parts.append("{flaggedStatus: \(f ? "true" : "false")}") }
    if let a = after { parts.append("{dateReceived: {_greaterThanEquals: new Date(\(Int64(a.timeIntervalSince1970 * 1000)))}}") }
    if let b = before { parts.append("{dateReceived: {_lessThan: new Date(\(Int64(b.timeIntervalSince1970 * 1000)))}}") }
    if parts.isEmpty { return nil }
    if parts.count == 1 { return parts[0] }
    return "{_and: [" + parts.joined(separator: ", ") + "]}"
  }

  /// Fallback search via AppleScript, scoped to specific mailboxes, all mailboxes in an account, or the unified Inbox.
  static func search(boxes: [MailID.Mailbox]?, account: String?, whose: String?, offset: Int, limit: Int) -> String {
    let boxLit = boxes.map { JSON.array($0.map { JSON.array([.string($0.account), .string($0.path)]) }) } ?? .null
    return js(
      """
      var spec = {boxes: \(Scripting.jsLiteral(boxLit)), account: \(Scripting.jsLiteral(account.map { JSON.string($0) } ?? .null))};
      var cond = \(whose ?? "null");
      var scopes = [];
      if (spec.boxes) scopes = spec.boxes.map(function (b) { return {ref: mbxOf(b[0], b[1]), acct: b[0], path: b[1]}; });
      else if (spec.account) scopes = Mail.accounts.byId(spec.account).mailboxes().map(function (mb) { return {ref: mb, acct: spec.account, path: mbxPath(mb)}; });
      else scopes = [{ref: Mail.inbox, acct: null, path: null}];
      var cands = [];
      for (var i = 0; i < scopes.length; i++) {
        var s = cond ? scopes[i].ref.messages.whose(cond) : scopes[i].ref.messages;
        var ids = safe(function () { return s.id(); }) || [];
        var dates = safe(function () { return s.dateReceived(); }) || [];
        for (var k = 0; k < ids.length; k++) cands.push([i, ids[k], ms(dates[k]) || 0]);
      }
      cands.sort(function (a, b) { return b[2] - a[2] || b[1] - a[1]; });
      var page = cands.slice(\(offset), \(offset + limit));
      var items = [];
      for (var j = 0; j < page.length; j++) {
        var sc = scopes[page[j][0]];
        try {
          var m = sc.ref.messages.byId(page[j][1]);
          var acct = sc.acct, path = sc.path;
          if (acct === null) { var mb = m.mailbox(); acct = acctOf(mb); path = mbxPath(mb); }
          items.push({rowid: page[j][1], account: acct, path: path, subject: safe(function () { return m.subject(); }),
            from: safe(function () { return m.sender(); }), to: safe(function () { return m.toRecipients.address(); }),
            date: page[j][2], read: safe(function () { return m.readStatus(); }), flagged: safe(function () { return m.flaggedStatus(); })});
        } catch (e) {}
      }
      JSON.stringify({total: cands.length, items: items});
      """)
  }

  /// Fetches full details for a single message.
  static func get(_ m: MailID.Message, text: Bool, source: Bool, headers: Bool) -> String {
    js(
      """
      var m = msgOf(\(Scripting.jsLiteral(m.mailbox.account)), \(Scripting.jsLiteral(m.mailbox.path)), \(m.rowid));
      JSON.stringify({
        subject: safe(function () { return m.subject(); }), from: safe(function () { return m.sender(); }),
        reply_to: safe(function () { return m.replyTo(); }),
        to: rcpts(m.toRecipients), cc: rcpts(m.ccRecipients), bcc: rcpts(m.bccRecipients),
        date: ms(safe(function () { return m.dateReceived(); })), date_sent: ms(safe(function () { return m.dateSent(); })),
        read: safe(function () { return m.readStatus(); }), flagged: safe(function () { return m.flaggedStatus(); }),
        flag_index: safe(function () { return m.flagIndex(); }), junk: safe(function () { return m.junkMailStatus(); }),
        message_id: safe(function () { return m.messageId(); }), size: safe(function () { return m.messageSize(); }),
        attachments: safe(function () { return m.mailAttachments().map(function (a) {
          return {id: String(a.id()), name: safe(function () { return a.name(); }), mime_type: safe(function () { return a.mimeType(); }),
            size: safe(function () { return a.fileSize(); }), downloaded: safe(function () { return a.downloaded(); })};
        }); }),
        content: \(text) ? safe(function () { return m.content(); }) : null,
        source: \(source) ? safe(function () { return m.source(); }) : null,
        headers: \(headers) ? safe(function () { return m.allHeaders(); }) : null
      });
      """)
  }

  /// Batch-updates messages. `ops` keys: read, flagged, flag_index, junk, move ([account, path]). Returns {ok, code?, message?} per item.
  static func update(_ ms: [MailID.Message], ops: JSON) -> String {
    js(
      """
      var items = \(Scripting.jsLiteral(JSON.array(ms.map { .array([.string($0.mailbox.account), .string($0.mailbox.path), .number(Double($0.rowid))]) })));
      var ops = \(Scripting.jsLiteral(ops));
      var target = ops.move ? mbxOf(ops.move[0], ops.move[1]) : null;
      var res = [];
      for (var i = 0; i < items.length; i++) {
        try {
          var m = msgOf(items[i][0], items[i][1], items[i][2]);
          if (ops.read !== undefined) m.readStatus = ops.read;
          if (ops.flag_index !== undefined) m.flagIndex = ops.flag_index;
          if (ops.flagged !== undefined) m.flaggedStatus = ops.flagged;
          if (ops.junk !== undefined) m.junkMailStatus = ops.junk;
          var after = {read: safe(function () { return m.readStatus(); }), flagged: safe(function () { return m.flaggedStatus(); }),
            flag_index: safe(function () { return m.flagIndex(); }), junk: safe(function () { return m.junkMailStatus(); })};
          if (target) m.mailbox = target;
          res.push({ok: true, after: after});
        } catch (e) { res.push(errInfo(e)); }
      }
      JSON.stringify(res);
      """)
  }

  /// Batch-deletes messages (moves to Trash). Returns {ok, code?, message?, subject?} per item.
  static func delete(_ ms: [MailID.Message]) -> String {
    js(
      """
      var items = \(Scripting.jsLiteral(JSON.array(ms.map { .array([.string($0.mailbox.account), .string($0.mailbox.path), .number(Double($0.rowid))]) })));
      var res = [];
      for (var i = 0; i < items.length; i++) {
        try {
          var m = msgOf(items[i][0], items[i][1], items[i][2]);
          var subj = safe(function () { return m.subject(); });
          Mail.delete(m);
          res.push({ok: true, subject: subj});
        } catch (e) { res.push(errInfo(e)); }
      }
      JSON.stringify(res);
      """)
  }

  /// Fetches subjects for a batch of messages, used in confirmation prompts.
  static func subjects(_ ms: [MailID.Message]) -> String {
    js(
      """
      var items = \(Scripting.jsLiteral(JSON.array(ms.map { .array([.string($0.mailbox.account), .string($0.mailbox.path), .number(Double($0.rowid))]) })));
      JSON.stringify(items.map(function (it) { return safe(function () { return msgOf(it[0], it[1], it[2]).subject(); }); }));
      """)
  }

  /// Saves an attachment to disk.
  static func saveAttachment(_ m: MailID.Message, attachmentID: String, to path: String) -> String {
    js(
      """
      var m = msgOf(\(Scripting.jsLiteral(m.mailbox.account)), \(Scripting.jsLiteral(m.mailbox.path)), \(m.rowid));
      var att = null;
      var all = m.mailAttachments();
      for (var i = 0; i < all.length; i++) if (String(all[i].id()) === \(Scripting.jsLiteral(attachmentID))) att = all[i];
      if (!att) throw new Error('NOT_FOUND: attachment ' + \(Scripting.jsLiteral(attachmentID)));
      if (att.downloaded() === false) throw new Error('Attachment has not been downloaded yet; open the message in Mail first');
      Mail.save(att, {in: Path(\(Scripting.jsLiteral(path)))});
      JSON.stringify({name: safe(function () { return att.name(); }), size: safe(function () { return att.fileSize(); })});
      """)
  }

  /// Fetches attachment metadata without saving to disk.
  static func attachmentInfo(_ m: MailID.Message, attachmentID: String) -> String {
    js(
      """
      var m = msgOf(\(Scripting.jsLiteral(m.mailbox.account)), \(Scripting.jsLiteral(m.mailbox.path)), \(m.rowid));
      var all = m.mailAttachments();
      var out = null;
      for (var i = 0; i < all.length; i++) if (String(all[i].id()) === \(Scripting.jsLiteral(attachmentID)))
        out = {name: safe(function () { return all[i].name(); }), size: safe(function () { return all[i].fileSize(); })};
      if (!out) throw new Error('NOT_FOUND: attachment ' + \(Scripting.jsLiteral(attachmentID)));
      JSON.stringify(out);
      """)
  }

  /// Reads a draft (outgoing message).
  static func draft(_ outgoingID: Int) -> String {
    js(
      """
      var o = draftOf(\(outgoingID));
      JSON.stringify({
        subject: safe(function () { return o.subject(); }), sender: safe(function () { return o.sender(); }),
        content: safe(function () { return String(o.content()); }),
        to: rcpts(o.toRecipients), cc: rcpts(o.ccRecipients), bcc: rcpts(o.bccRecipients),
        attachments: safe(function () { return o.content.attachments().map(function (a) { var f = a.fileName(); return f ? f.toString() : null; }); }),
        visible: safe(function () { return o.visible(); })
      });
      """)
  }

  // MARK: - AppleScript (Drafts)

  enum DraftTarget {
    case create
    case existing(Int)
    case reply(MailID.Message, all: Bool)
    case forward(MailID.Message)
  }

  struct DraftFields {
    var subject: String?
    /// Replaces body on create/update; prepends to body on reply/forward.
    var body: String?
    var to: [MailID.Address]?
    var cc: [MailID.Address]?
    var bcc: [MailID.Address]?
    /// Attachment file paths (absolute) to add.
    var attachments: [String] = []
    /// Sending account UUID.
    var account: String?
  }

  /// Builds an AppleScript mailbox reference, e.g. `mailbox "Child" of mailbox "Parent" of account id "UUID"`.
  static func mailboxRef(_ mb: MailID.Mailbox, nested: Bool) -> String {
    let comps = nested ? mb.components.reversed().map { "mailbox \(Scripting.quote($0))" } : ["mailbox \(Scripting.quote(mb.path))"]
    var ref = comps.joined(separator: " of ")
    if mb.account != "local" { ref += " of account id \(Scripting.quote(mb.account))" }
    return ref
  }

  /// Looks up a message into variable `m`, trying nested mailbox components first and falling back to the full path.
  /// Uses raw class «class mssg» because `message id` is a property in Mail's dictionary, so `message id 7` does not compile.
  static func messageLookup(_ m: MailID.Message) -> String {
    """
      try
        set m to «class mssg» id \(m.rowid) of \(mailboxRef(m.mailbox, nested: true))
        get id of m
      on error
        set m to «class mssg» id \(m.rowid) of \(mailboxRef(m.mailbox, nested: false))
      end try

    """
  }

  static func recipientLines(_ kind: String, _ list: [MailID.Address]) -> String {
    var s = "    delete every \(kind) recipient\n"
    for a in list {
      var props = "address:\(Scripting.quote(a.address))"
      if let n = a.name { props += ", name:\(Scripting.quote(n))" }
      s += "    make new \(kind) recipient at end of \(kind) recipients with properties {\(props)}\n"
    }
    return s
  }

  /// Creates or updates a draft and returns its outgoing message ID.
  static func draftScript(_ target: DraftTarget, _ f: DraftFields) -> String {
    var s = "tell application id \"com.apple.mail\"\n"
    var prepend = false
    switch target {
    case .create:
      s += "  set o to make new outgoing message with properties {visible:false}\n"
    case .existing(let id):
      s += "  set o to first outgoing message whose id is \(id)\n"
    case .reply(let m, let all):
      s += messageLookup(m)
      s += "  set o to reply m opening window false reply to all \(all ? "true" : "false")\n"
      prepend = true
    case .forward(let m):
      s += messageLookup(m)
      s += "  set o to forward m opening window false\n"
      prepend = true
    }
    if let subj = f.subject { s += "  set subject of o to \(Scripting.quote(subj))\n" }
    if let acct = f.account {
      let a = "account id \(Scripting.quote(acct))"
      s += "  set sender of o to (full name of \(a)) & \" <\" & (item 1 of email addresses of \(a)) & \">\"\n"
    }
    if f.to != nil || f.cc != nil || f.bcc != nil {
      s += "  tell o\n"
      if let l = f.to { s += recipientLines("to", l) }
      if let l = f.cc { s += recipientLines("cc", l) }
      if let l = f.bcc { s += recipientLines("bcc", l) }
      s += "  end tell\n"
    }
    if let body = f.body {
      if prepend {
        s += """
            try
              tell content of o to make new paragraph at before first paragraph with data (\(Scripting.quote(body)) & return & return)
            on error
              set content of o to \(Scripting.quote(body))
            end try

          """
      } else {
        s += "  set content of o to \(Scripting.quote(body))\n"
      }
    }
    for p in f.attachments {
      s += "  tell content of o to make new attachment with properties {file name:(POSIX file \(Scripting.quote(p)) as alias)} at after last paragraph\n"
    }
    s += "  try\n    save o\n  end try\n"
    s += "  return id of o\nend tell\n"
    return s
  }

  /// Sends a draft and returns Mail's boolean result.
  static func sendScript(_ outgoingID: Int) -> String {
    "tell application id \"com.apple.mail\"\n  set o to first outgoing message whose id is \(outgoingID)\n  return send o\nend tell\n"
  }
}
