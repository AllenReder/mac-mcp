import Foundation

/// JXA scripts for Notes. Parameters arrive in `P` (see JXAEnvelope), and dates are returned as millisecond timestamps.
enum NotesScripts {
  static let prelude = #"""
    const Notes = Application('Notes');
    const DELETED_FOLDER_NAMES = ['Recently Deleted', '最近删除', '最近刪除', '最近刪除的項目'];
    function isDeletedFolder(name) { return DELETED_FOLDER_NAMES.indexOf(String(name || '')) >= 0; }
    function getNote(id) {
      const n = Notes.notes.byId(id);
      try { n.name(); } catch (e) { fail('NOT_FOUND', 'Note not found: ' + id); }
      return n;
    }
    function getFolder(id) {
      const f = Notes.folders.byId(id);
      try { f.name(); } catch (e) { fail('NOT_FOUND', 'Folder not found: ' + id); }
      return f;
    }
    function getAccount(id) {
      const a = Notes.accounts.byId(id);
      try { a.name(); } catch (e) { fail('NOT_FOUND', 'Account not found: ' + id); }
      return a;
    }
    // All folders (including subfolders), deduplicated by ID
    function allFolders() {
      const out = [];
      const seen = {};
      function walk(f) {
        const id = f.id();
        if (seen[id]) return;
        seen[id] = true;
        out.push(f);
        try { f.folders().forEach(walk); } catch (e) {}
      }
      Notes.folders().forEach(walk);
      return out;
    }
    function noteMeta(n) {
      const m = { id: n.id(), title: n.name(), created: ms(n.creationDate()), modified: ms(n.modificationDate()),
        locked: n.passwordProtected(), shared: false, folder_id: null, folder: null };
      try { m.shared = n.shared(); } catch (e) {}
      try { const c = n.container(); m.folder_id = c.id(); m.folder = c.name(); } catch (e) {}
      try { m.attachment_count = n.attachments.length; } catch (e) { m.attachment_count = 0; }
      m.in_recently_deleted = isDeletedFolder(m.folder);
      return m;
    }
    function snippet(text, title, q) {
      if (!text) return '';
      let t = String(text).replace(/\uFFFC/g, '');
      const nl = t.indexOf('\n');
      const first = (nl < 0 ? t : t.slice(0, nl)).trim();
      if (title && first === String(title).trim()) t = nl < 0 ? '' : t.slice(nl + 1);
      t = t.replace(/\s+/g, ' ').trim();
      const max = 160;
      if (q) {
        const k = t.toLowerCase().indexOf(String(q).toLowerCase());
        if (k > 60) {
          const s = k - 40;
          return '…' + t.slice(s, s + max) + (s + max < t.length ? '…' : '');
        }
      }
      return t.length > max ? t.slice(0, max) + '…' : t;
    }
    function escapeRe(s) { return String(s).replace(/[.*+?^${}()|[\]\\]/g, '\\$&'); }
    function hasTag(text, tag) {
      const t = String(tag).replace(/^#/, '');
      if (!t) return false;
      return new RegExp('(^|[^\\p{L}\\p{N}_#/&])#' + escapeRe(t) + '(?![\\p{L}\\p{N}_\\-])', 'iu').test(String(text || ''));
    }
    """#

  /// Lists accounts and folders. P: {account_id?}
  static let folders = #"""
    const dflt = (function () { try { return Notes.defaultAccount().id(); } catch (e) { return null; } })();
    const accs = P.account_id ? [getAccount(P.account_id)] : Notes.accounts();
    return accs.map(function (a) {
      const aid = a.id();
      let dfid = null;
      try { dfid = a.defaultFolder().id(); } catch (e) {}
      const out = [];
      const seen = {};
      function walk(f, parent) {
        const id = f.id();
        if (seen[id]) return;
        seen[id] = true;
        let count = null, shared = false;
        try { count = f.notes.length; } catch (e) {}
        try { shared = f.shared(); } catch (e) {}
        const name = f.name();
        out.push({ id: id, name: name, parent_id: parent, note_count: count, shared: shared, is_default: id === dfid,
          recently_deleted: isDeletedFolder(name) });
        f.folders().forEach(function (c) { walk(c, id); });
      }
      a.folders().forEach(function (f) {
        let parent = null;
        try { const cid = f.container().id(); if (cid.indexOf('/ICFolder/') >= 0) parent = cid; } catch (e) {}
        walk(f, parent);
      });
      return { id: aid, name: a.name(), is_default: aid === dflt, folders: out };
    });
    """#

  /// Searches notes. P: {folder_id?, query?, tags?, modified_after?}
  /// Reads full plaintext for filtering and snippets when query or tags are set; otherwise reads metadata only and fetches snippets separately.
  static let search = #"""
    const q = P.query ? String(P.query).toLowerCase() : null;
    const tags = P.tags || [];
    const needText = !!q || tags.length > 0;
    const after = P.modified_after;
    const folders = P.folder_id ? [getFolder(P.folder_id)] : allFolders();
    const out = [];
    const seen = {};
    folders.forEach(function (f) {
      const fname = f.name();
      if (!P.folder_id && isDeletedFolder(fname)) return;
      const fid = f.id();
      const ns = f.notes;
      const ids = ns.id();
      if (!ids.length) return;
      const names = ns.name(), mods = ns.modificationDate(), locks = ns.passwordProtected();
      let texts = null;
      if (needText) { try { texts = ns.plaintext(); } catch (e) { texts = null; } }
      for (let i = 0; i < ids.length; i++) {
        if (seen[ids[i]]) continue;
        const m = mods[i] ? mods[i].getTime() : 0;
        if (after != null && m < after) continue;
        let snip = null;
        if (needText) {
          let text = '';
          if (!locks[i]) {
            if (texts) text = texts[i] || '';
            else { try { text = Notes.notes.byId(ids[i]).plaintext() || ''; } catch (e) { text = ''; } }
          }
          if (q && ((names[i] || '') + '\n' + text).toLowerCase().indexOf(q) < 0) continue;
          if (tags.length && !tags.every(function (t) { return hasTag(text, t); })) continue;
          snip = locks[i] ? '' : snippet(text, names[i], q);
        }
        seen[ids[i]] = true;
        out.push({ id: ids[i], title: names[i], folder_id: fid, folder: fname, modified: m, locked: locks[i], snippet: snip });
      }
    });
    return out;
    """#

  /// Fetches snippets for a batch of notes. P: {ids}
  static let snippets = #"""
    const out = {};
    P.ids.forEach(function (id) {
      try {
        const n = Notes.notes.byId(id);
        if (n.passwordProtected()) { out[id] = ''; return; }
        out[id] = snippet(n.plaintext(), n.name(), null);
      } catch (e) { out[id] = null; }
    });
    return out;
    """#

  /// Fetches metadata without bodies. P: {ids}
  static let info = #"""
    return P.ids.map(function (id) {
      try { return noteMeta(getNote(id)); } catch (e) { return { id: id, error: (e.macmcp && e.macmcp.message) || String(e) }; }
    });
    """#

  /// Fetches full note details: metadata, HTML body, plaintext, and attachments. P: {id}
  static let get = #"""
    const n = getNote(P.id);
    const m = noteMeta(n);
    if (m.locked) fail('LOCKED', 'Note is locked: ' + m.title);
    m.body = n.body();
    m.text = n.plaintext();
    const atts = n.attachments;
    const aids = atts.id();
    const anames = atts.name();
    let acids = [];
    try { acids = atts.contentIdentifier(); } catch (e) {}
    m.attachments = aids.map(function (id, i) {
      let url = null;
      try { url = atts[i].url(); } catch (e) {}
      return { id: id, name: anames[i], content_id: acids[i] || null, url: url || null };
    });
    return m;
    """#

  /// Creates a note. P: {html, folder_id?}
  static let create = #"""
    const f = P.folder_id ? getFolder(P.folder_id) : Notes.defaultAccount().defaultFolder();
    const n = Notes.make({ new: 'note', at: f, withProperties: { body: P.html } });
    const m = noteMeta(n);
    m.text = n.plaintext();
    return m;
    """#

  /// Replaces a note's body. P: {id, html, expect_modified?}
  /// `expect_modified` is the modification timestamp from read time; a mismatch raises CONFLICT.
  static let setBody = #"""
    const n = getNote(P.id);
    if (n.passwordProtected()) fail('LOCKED', 'Note is locked: ' + n.name());
    if (P.expect_modified != null) {
      const cur = ms(n.modificationDate());
      if (cur !== P.expect_modified) fail('CONFLICT', 'Note was modified after it was read');
    }
    n.body = P.html;
    const m = noteMeta(n);
    m.text = n.plaintext();
    return m;
    """#

  /// Reads a note's body for appending/prepending. P: {id}
  static let body = #"""
    const n = getNote(P.id);
    const m = noteMeta(n);
    if (m.locked) fail('LOCKED', 'Note is locked: ' + m.title);
    m.body = n.body();
    return m;
    """#

  /// Updates a note's title and/or moves it to another folder. P: {id, title?, folder_id?}
  static let updateMetadata = #"""
    let n = getNote(P.id);
    if (P.title != null) {
      if (n.passwordProtected()) fail('LOCKED', 'Note is locked and its title cannot be changed: ' + n.name());
      n.name = P.title;
    }
    let moved = false;
    if (P.folder_id) {
      const f = getFolder(P.folder_id);
      const oldId = n.id();
      const name = n.name();
      Notes.move(n, { to: f });
      moved = true;
      const same = Notes.notes.byId(oldId);
      let ok = false;
      try { same.name(); ok = true; } catch (e) {}
      if (ok) n = same;
      else {
        // Moving across accounts creates a new note; locate the most recently modified match by title in the target folder
        const c = f.notes.whose({ name: name });
        const ids = c.id();
        if (!ids.length) fail('APP_ERROR', 'Note not found after moving');
        const mods = c.modificationDate();
        let best = 0;
        for (let i = 1; i < ids.length; i++) if (mods[i] > mods[best]) best = i;
        n = Notes.notes.byId(ids[best]);
      }
    }
    const m = noteMeta(n);
    m.moved = moved;
    return m;
    """#

  /// Creates a folder. P: {name, account_id?, parent_id?}
  static let folderCreate = #"""
    const container = P.parent_id ? getFolder(P.parent_id) : (P.account_id ? getAccount(P.account_id) : Notes.defaultAccount());
    const f = Notes.make({ new: 'folder', at: container, withProperties: { name: P.name } });
    let parent = null;
    try { const cid = f.container().id(); if (cid.indexOf('/ICFolder/') >= 0) parent = cid; } catch (e) {}
    return { id: f.id(), name: f.name(), parent_id: parent };
    """#

  /// Fetches attachment metadata. P: {id}
  static let attachment = #"""
    const a = Notes.attachments.byId(P.id);
    let name;
    try { name = a.name(); } catch (e) { fail('NOT_FOUND', 'Attachment not found: ' + P.id); }
    let url = null;
    try { url = a.url(); } catch (e) {}
    let note = null;
    try { note = a.container().id(); } catch (e) {}
    return { id: P.id, name: name, url: url || null, note_id: note };
    """#

  /// Saves an attachment to disk. P: {id, path}
  static let attachmentSave = #"""
    const a = Notes.attachments.byId(P.id);
    try { a.name(); } catch (e) { fail('NOT_FOUND', 'Attachment not found: ' + P.id); }
    Notes.save(a, { in: Path(P.path) });
    return { path: P.path };
    """#

  /// Deletes notes (moves to Recently Deleted). P: {ids}
  static let delete = #"""
    return P.ids.map(function (id) {
      try {
        const n = getNote(id);
        const title = n.name();
        let wasDeleted = false;
        try { wasDeleted = isDeletedFolder(n.container().name()); } catch (e) {}
        Notes.delete(n);
        return { id: id, ok: true, title: title, was_in_recently_deleted: wasDeleted };
      } catch (e) {
        return { id: id, ok: false, code: (e.macmcp && e.macmcp.code) || 'APP_ERROR', message: (e.macmcp && e.macmcp.message) || String(e.message || e), number: e.errorNumber || 0 };
      }
    });
    """#
}
