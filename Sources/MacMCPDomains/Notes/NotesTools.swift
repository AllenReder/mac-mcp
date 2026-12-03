import AppKit
import Foundation
import MacMCPCore
import UniformTypeIdentifiers

/// notes_read / notes_write / notes_delete.
///
/// Backed by Notes JXA scripts (`NotesScripts`). Note bodies are HTML natively; Markdown conversion lives in `NotesHTML`.
enum NotesTools {
  static var all: [ToolSpec] { [read, write, delete] }

  static let perms: [Permission] = [.automation("com.apple.Notes")]

  // MARK: - Helpers

  static func run(_ body: String, _ params: [String: JSON]) async throws -> JSON {
    try await JXAEnvelope.run(prelude: NotesScripts.prelude, body: body, params: .object(params))
  }

  static func native(_ id: String, _ kind: String) throws -> String { try TypedID.native(id, kind: kind) }

  static func date(_ v: JSON?) -> Date? { v?.doubleValue.map { Date(timeIntervalSince1970: $0 / 1000) } }

  /// Version token derived from modification timestamp in milliseconds.
  static func version(_ v: JSON?) -> String? { v?.doubleValue.map { String(Int64($0)) } }

  static func typed(_ kind: String, _ v: JSON?) -> String? { v?.stringValue.map { TypedID.make(kind, $0) } }

  static func toHTML(_ body: String, format: String) -> String {
    switch format {
    case "html": return body
    case "text": return NotesHTML.fromText(body)
    default: return NotesHTML.fromMarkdown(body)
    }
  }

  /// Checks whether the written HTML appears in the read-back plain text (comparing only letters and digits).
  static func contains(_ plain: String, html: String) -> Bool {
    let want = NotesHTML.squeezed(NotesHTML.plainText(html))
    return want.isEmpty || NotesHTML.squeezed(plain).contains(want)
  }

  /// Removes the leading title line from plain text.
  static func dropTitleLine(_ text: String, _ title: String) -> String {
    let t = text.replacingOccurrences(of: "\u{FFFC}", with: "[attachment]")
    guard let nl = t.firstIndex(of: "\n") else { return NotesHTML.sameText(t, title) ? "" : t }
    return NotesHTML.sameText(String(t[..<nl]), title) ? String(t[t.index(after: nl)...]) : t
  }

  static func attachmentType(name: String?, url: String?) -> String {
    if let url, !url.isEmpty, !url.hasPrefix("file:") { return "url" }
    let ext = ((name ?? "") as NSString).pathExtension
    guard !ext.isEmpty, let t = UTType(filenameExtension: ext) else { return "unknown" }
    return t.preferredMIMEType ?? t.identifier
  }

  static func summaryJSON(_ o: JSON) -> JSON {
    JSON.obj([
      "id": typed("note", o["id"]),
      "title": o["title"]?.stringValue,
      "snippet": o["snippet"]?.stringValue,
      "folder_id": typed("nfolder", o["folder_id"]),
      "folder": o["folder"]?.stringValue,
      "modified": date(o["modified"]),
      "locked": o["locked"]?.boolValue,
    ])
  }

  static func metaJSON(_ o: JSON, extra: [String: JSON] = [:]) -> JSON {
    guard case .object(var base) = JSON.obj([
      "id": typed("note", o["id"]),
      "title": o["title"]?.stringValue,
      "folder_id": typed("nfolder", o["folder_id"]),
      "folder": o["folder"]?.stringValue,
      "created": date(o["created"]),
      "modified": date(o["modified"]),
      "locked": o["locked"]?.boolValue,
      "shared": o["shared"]?.boolValue,
      "attachment_count": o["attachment_count"]?.intValue,
      "version": version(o["modified"]),
    ])
    else { return .null }
    for (k, v) in extra { base[k] = v }
    return .object(base)
  }

  /// Fetches metadata for a single note, throwing NOT_FOUND if missing.
  static func fetchMeta(_ nid: String) async throws -> JSON {
    let r = try await run(NotesScripts.info, ["ids": [.string(nid)]])
    guard let m = r.arrayValue?.first else { throw ToolError.notFound("note note:\(nid)") }
    if let e = m["error"]?.stringValue { throw ToolError(.notFound, e) }
    return m
  }

  /// AppleScript can only rewrite the entire body; prompt for confirmation when the note has attachments.
  static func rewriteConfirm(_ args: Args, verb: String) async throws -> String? {
    guard let id = try args.string("id"), let nid = try? native(id, "note") else { return nil }
    guard let m = try? await fetchMeta(nid), let n = m["attachment_count"]?.intValue, n > 0 else { return nil }
    return "\(verb) requires rewriting the entire body of note \"\(m["title"]?.stringValue ?? "")\" via AppleScript. "
      + "This note has \(n) attachment\(n == 1 ? "" : "s"), which may be lost after rewriting (unverified). Continue?"
  }

  // MARK: - notes_read

  static let read = ToolSpec(
    name: "notes_read", title: "Read Notes",
    description: "Bodies default to Markdown (html for raw). Locked notes return LOCKED.",
    group: "core", annotation: .R,
    params: [
      Param("account_id", .string, "naccount:..."),
      Param("query", .string, "Match title/body"),
      Param("folder_id", .string, "nfolder:... (default excludes Recently Deleted)"),
      .dateTime("modified_after"),
      Param("tags", .array(.string), "Match all #tags (excludes locked)"),
      .limit, .cursor,
      .id("note:..."),
      Param("format", .enumeration(["markdown", "html", "text"]), "Default markdown"),
    ],
    actions: [
      ActionSpec("folders", "List accounts & folders", optional: ["account_id"], effect: .read, permissions: perms) { args, _ in
        var p: [String: JSON] = [:]
        if let a = try args.string("account_id") { p["account_id"] = .string(try native(a, "naccount")) }
        let r = try await run(NotesScripts.folders, p)
        let items = (r.arrayValue ?? []).map { acc -> JSON in
          JSON.obj([
            "id": typed("naccount", acc["id"]),
            "name": acc["name"]?.stringValue,
            "is_default": acc["is_default"]?.boolValue,
            "folders": (acc["folders"]?.arrayValue ?? []).map { f in
              JSON.obj([
                "id": typed("nfolder", f["id"]),
                "name": f["name"]?.stringValue,
                "parent_id": typed("nfolder", f["parent_id"]),
                "note_count": f["note_count"]?.intValue,
                "shared": f["shared"]?.boolValue,
                "is_default": f["is_default"]?.boolValue,
                "recently_deleted": f["recently_deleted"]?.boolValue == true ? true : nil,
              ])
            },
          ])
        }
        return .items(items, summary: "\(items.count) \(items.count == 1 ? "account" : "accounts")")
      },
      ActionSpec(
        "search", "Search (newest modified first)",
        optional: ["query", "folder_id", "modified_after", "tags", "limit", "cursor"],
        effect: .read, permissions: perms,
        example: #"{"action":"search","query":"weekly report","modified_after":"2026-11-01"}"#
      ) { args, _ in
        var p: [String: JSON] = [:]
        if let q = try args.string("query"), !q.isEmpty { p["query"] = .string(q) }
        if let f = try args.string("folder_id") { p["folder_id"] = .string(try native(f, "nfolder")) }
        if let d = try args.date("modified_after") { p["modified_after"] = .number(d.date.timeIntervalSince1970 * 1000) }
        let tags = (try args.stringArray("tags") ?? []).map { $0.hasPrefix("#") ? String($0.dropFirst()) : $0 }
          .filter { !$0.isEmpty }
        if !tags.isEmpty { p["tags"] = .array(tags.map { .string($0) }) }
        let r = try await run(NotesScripts.search, p)
        var rows = r.arrayValue ?? []
        rows.sort { ($0["modified"]?.doubleValue ?? 0) > ($1["modified"]?.doubleValue ?? 0) }
        let pg = try args.page()
        var (page, next) = Pagination.slice(rows, limit: pg.limit, offset: pg.offset)
        let missing = page.filter { ($0["snippet"] ?? .null).isNull && $0["locked"]?.boolValue != true }
          .compactMap { $0["id"]?.stringValue }
        if !missing.isEmpty,
          let snips = try? await run(NotesScripts.snippets, ["ids": .array(missing.map { .string($0) })]).objectValue
        {
          page = page.map { o in
            guard case .object(var d) = o, let id = d["id"]?.stringValue, let s = snips[id] else { return o }
            d["snippet"] = s
            return .object(d)
          }
        }
        var warnings: [String] = []
        if !tags.isEmpty { warnings.append("tags are matched against #tag text in note bodies; locked notes are excluded.") }
        return .items(page.map(summaryJSON), next: next, warnings: warnings)
      },
      ActionSpec(
        "get", "Read note & attachments", required: ["id"], optional: ["format"], effect: .read,
        permissions: perms, example: #"{"action":"get","id":"note:x-coredata://…/ICNote/p123"}"#
      ) { args, _ in
        let nid = try native(try args.requiredString("id"), "note")
        let format = try args.string("format") ?? "markdown"
        let r = try await run(NotesScripts.get, ["id": .string(nid)])
        let title = r["title"]?.stringValue ?? ""
        let html = r["body"]?.stringValue ?? ""
        let text = r["text"]?.stringValue ?? ""
        var warnings: [String] = []
        let body: String
        switch format {
        case "html":
          body = html
        case "text":
          body = dropTitleLine(text, title)
        default:
          let md = NotesHTML.toMarkdown(html, dropTitle: title)
          body = md.markdown
          warnings = md.warnings
        }
        let atts = (r["attachments"]?.arrayValue ?? []).map { a -> JSON in
          JSON.obj([
            "attachment_id": typed("nattach", a["id"]),
            "name": a["name"]?.stringValue,
            "type": attachmentType(name: a["name"]?.stringValue, url: a["url"]?.stringValue),
            "url": a["url"]?.stringValue,
          ])
        }
        let item = metaJSON(
          r,
          extra: [
            "body": .string(body), "format": .string(format), "attachments": .array(atts),
            "tags": .array(NotesHTML.hashtags(text).map { .string($0) }),
          ])
        return .item(item, warnings: warnings, summary: "Note \"\(title)\"")
      },
    ])

  // MARK: - notes_write

  static let write = ToolSpec(
    name: "notes_write", title: "Write Notes",
    description: "body defaults to Markdown; replace preserves title; rewrites confirm if note has attachments.",
    group: "core", annotation: .W,
    params: [
      .id("note:..."),
      Param("title", .string),
      Param("body", .string),
      Param("format", .enumeration(["markdown", "html", "text"]), "Default markdown"),
      Param("folder_id", .string, "nfolder:..."),
      Param("name", .string),
      Param("account_id", .string, "naccount:..."),
      Param("parent_id", .string, "Parent nfolder:..."),
      Param("attachment_id", .string, "nattach:..."),
      Param("dest_dir", .string, "Export dir"),
      Param("overwrite", .boolean, "Trashes existing file when true"),
      .requestID, .ifVersion,
    ],
    actions: [
      ActionSpec(
        "create", "Create note", required: ["title", "body"],
        optional: ["format", "folder_id", "request_id"],
        effect: .create, permissions: perms,
        example: ###"{"action":"create","title":"Meeting Notes","body":"## Decisions\n- Deliver first draft by Friday\n- **Budget** TBD"}"###
      ) { args, ctx in
        try await ctx.idempotent(args) {
          let title = try args.requiredString("title")
          let body = try args.string("body") ?? ""
          let format = try args.string("format") ?? "markdown"
          let content = toHTML(body, format: format)
          var p: [String: JSON] = ["html": .string(NotesHTML.composeBody(title: title, content: content))]
          if let f = try args.string("folder_id") { p["folder_id"] = .string(try native(f, "nfolder")) }
          let r = try await run(NotesScripts.create, p)
          let applied = ["title", "body"] + (args.has("folder_id") ? ["folder_id"] : [])
          let verified =
            NotesHTML.sameText(r["title"]?.stringValue ?? "", title)
            && contains(r["text"]?.stringValue ?? "", html: content)
          return .write(metaJSON(r), applied: applied, verified: verified, summary: "Created note \"\(title)\"")
        }
      },
      ActionSpec(
        "append", "Append to note", required: ["id", "body"], optional: ["format"], effect: .modify,
        confirm: .when { args, _ in try await rewriteConfirm(args, verb: "Appending content") }, permissions: perms,
        example: #"{"action":"append","id":"note:…","body":"- New item"}"#
      ) { args, _ in try await addText(args, prepend: false) },
      ActionSpec(
        "prepend", "Insert after title", required: ["id", "body"], optional: ["format"], effect: .modify,
        confirm: .when { args, _ in try await rewriteConfirm(args, verb: "Prepending content") }, permissions: perms
      ) { args, _ in try await addText(args, prepend: true) },
      ActionSpec(
        "replace", "Replace body (keeps title)", required: ["id", "body"], optional: ["format", "if_version"],
        effect: .modify, confirm: .when { args, _ in try await rewriteConfirm(args, verb: "Replacing the body") },
        permissions: perms
      ) { args, _ in
        let nid = try native(try args.requiredString("id"), "note")
        let format = try args.string("format") ?? "markdown"
        let cur = try await run(NotesScripts.body, ["id": .string(nid)])
        if let v = try args.string("if_version"), v != version(cur["modified"]) {
          throw ToolError(.conflict, "Note has been modified (current version \(version(cur["modified"]) ?? "?"))", fix: "Read the note again before making changes")
        }
        let title = cur["title"]?.stringValue ?? ""
        let content = toHTML(try args.string("body") ?? "", format: format)
        let r = try await run(
          NotesScripts.setBody,
          [
            "id": .string(nid), "html": .string(NotesHTML.composeBody(title: title, content: content)),
            "expect_modified": cur["modified"] ?? .null,
          ])
        var warnings: [String] = []
        if let n = cur["attachment_count"]?.intValue, n > 0 {
          warnings.append("The note body was fully rewritten; it previously had \(n) attachment\(n == 1 ? "" : "s") and now has \(r["attachment_count"]?.intValue ?? 0). Please verify that attachments are still intact.")
        }
        return .write(
          metaJSON(r), applied: ["body"], verified: contains(r["text"]?.stringValue ?? "", html: content),
          warnings: warnings, summary: "Replaced body of note \"\(title)\"")
      },
      ActionSpec(
        "update_metadata", "Rename or move note", required: ["id"],
        optional: ["title", "folder_id"],
        effect: .modify, permissions: perms,
        example: #"{"action":"update_metadata","id":"note:…","title":"New Title","folder_id":"nfolder:…"}"#
      ) { args, _ in
        let nid = try native(try args.requiredString("id"), "note")
        let title = try args.string("title")
        let folder = try args.string("folder_id").map { try native($0, "nfolder") }
        if title == nil && folder == nil { throw ToolError.invalid("No fields specified to update") }

        var applied: [String] = []
        var warnings: [String] = []
        var p: [String: JSON] = ["id": .string(nid)]
        if let title {
          p["title"] = .string(title)
          applied.append("title")
        }
        if let folder {
          p["folder_id"] = .string(folder)
          applied.append("folder_id")
        }
        let r = try await run(NotesScripts.updateMetadata, p)
        if (r["id"]?.stringValue ?? nid) != nid { warnings.append("Moving the note across accounts changed its ID; see item.id for the new ID.") }
        let verified =
          (title.map { NotesHTML.sameText(r["title"]?.stringValue ?? "", $0) } ?? true)
          && (folder.map { r["folder_id"]?.stringValue == $0 } ?? true)
        return .write(metaJSON(r), applied: applied, verified: verified, warnings: warnings)
      },
      ActionSpec(
        "folder_create", "Create folder", required: ["name"], optional: ["account_id", "parent_id"],
        exclusive: [["account_id", "parent_id"]], effect: .create, permissions: perms
      ) { args, _ in
        let name = try args.requiredString("name")
        var p: [String: JSON] = ["name": .string(name)]
        if let a = try args.string("account_id") { p["account_id"] = .string(try native(a, "naccount")) }
        if let f = try args.string("parent_id") { p["parent_id"] = .string(try native(f, "nfolder")) }
        let r = try await run(NotesScripts.folderCreate, p)
        let item = JSON.obj([
          "id": typed("nfolder", r["id"]), "name": r["name"]?.stringValue, "parent_id": typed("nfolder", r["parent_id"]),
        ])
        return .write(
          item, applied: ["name"] + (args.has("parent_id") ? ["parent_id"] : []) + (args.has("account_id") ? ["account_id"] : []),
          verified: r["name"]?.stringValue == name, summary: "Created folder \"\(name)\"")
      },
      ActionSpec(
        "attachment_export", "Export attachment", required: ["attachment_id", "dest_dir"], optional: ["overwrite"],
        effect: .create, permissions: perms,
        availability: { .unverified("Exports attachments via the Notes AppleScript save command; writing to the target directory under sandboxing has not been verified yet.") }
      ) { args, ctx in
        let aid = try native(try args.requiredString("attachment_id"), "nattach")
        let dir = try Paths.outputDirectory(try args.requiredString("dest_dir"), config: ctx.config)
        let overwrite = try args.bool("overwrite") ?? false
        let info = try await run(NotesScripts.attachment, ["id": .string(aid)])
        var name = info["name"]?.stringValue ?? ""
        if name.isEmpty { name = "attachment" }
        let url = try Paths.outputFile(in: dir, name: name, overwrite: overwrite)
        if overwrite && FileManager.default.fileExists(atPath: url.path) {
          do { try FileManager.default.trashItem(at: url, resultingItemURL: nil) } catch {
            throw ToolError.app("Failed to move existing file to Trash: \(url.path)", underlying: error)
          }
        }
        _ = try await run(NotesScripts.attachmentSave, ["id": .string(aid), "path": .string(url.path)])
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue
        let item = JSON.obj([
          "attachment_id": TypedID.make("nattach", aid), "name": name, "path": url.path, "size": size,
          "type": attachmentType(name: name, url: info["url"]?.stringValue),
        ])
        return .write(item, applied: ["dest_dir"], verified: size != nil, summary: "Exported to \(url.path)")
      },
    ])

  static func addText(_ args: Args, prepend: Bool) async throws -> ToolResult {
    let nid = try native(try args.requiredString("id"), "note")
    let body = try args.string("body") ?? ""
    let format = try args.string("format") ?? "markdown"
    let add = toHTML(body, format: format)

    let cur = try await run(NotesScripts.body, ["id": .string(nid)])
    let old = cur["body"]?.stringValue ?? ""
    let html = prepend ? NotesHTML.insertingAfterFirstBlock(old, add) : NotesHTML.appending(old, add)
    let r = try await run(
      NotesScripts.setBody, ["id": .string(nid), "html": .string(html), "expect_modified": cur["modified"] ?? .null])
    var warnings: [String] = []
    if let n = cur["attachment_count"]?.intValue, n > 0 {
      warnings.append("The note body was fully rewritten; it previously had \(n) attachment\(n == 1 ? "" : "s") and now has \(r["attachment_count"]?.intValue ?? 0). Please verify that attachments are still intact.")
    }
    return .write(
      metaJSON(r), applied: ["body"], verified: contains(r["text"]?.stringValue ?? "", html: add), warnings: warnings,
      summary: "\(prepend ? "Prepended" : "Appended") to note \"\(r["title"]?.stringValue ?? "")\"")
  }

  // MARK: - notes_delete

  static let delete = ToolSpec(
    name: "notes_delete", title: "Delete Notes",
    description: "Move notes to Recently Deleted (30d recovery); notes already there are deleted permanently with confirmation. Confirms when >1.",
    group: "core", annotation: .W,
    params: [.ids("note:...")],
    actions: [
      ActionSpec(
        "", "Delete notes", required: ["ids"], effect: .remove, recoverable: true,
        confirm: .when { args, _ in
          let ids = try args.ids()
          let natives = try ids.map { try native($0, "note") }
          guard let info = (try? await run(NotesScripts.info, ["ids": .array(natives.map { .string($0) })]))?.arrayValue
          else {
            // Cannot check whether notes are already in Recently Deleted when metadata fails to load; confirm as potentially permanent
            return "Delete \(ids.count) note\(ids.count == 1 ? "" : "s")? Their metadata could not be read, so it is unknown whether any are already in Recently Deleted; notes already there will be permanently deleted and cannot be recovered. Continue?"
          }
          let permanent = info.filter { $0["in_recently_deleted"]?.boolValue == true }
          if ids.count <= 1 && permanent.isEmpty { return nil }
          let titles = info.compactMap { $0["title"]?.stringValue }.prefix(10).map { "· \($0)" }
          var msg = "Delete \(ids.count) note\(ids.count == 1 ? "" : "s") (move to Recently Deleted):\n" + titles.joined(separator: "\n")
          if !permanent.isEmpty {
            msg += "\n\n\(permanent.count) of them \(permanent.count == 1 ? "is" : "are") already in Recently Deleted and will be permanently deleted and cannot be recovered."
          }
          return msg
        },
        permissions: perms
      ) { args, _ in
        let ids = try args.ids()
        let natives = try ids.map { try native($0, "note") }
        let r = try await run(NotesScripts.delete, ["ids": .array(natives.map { .string($0) })])
        let rows = r.arrayValue ?? []
        let results = zip(ids, rows).map { id, o -> BatchResult in
          if o["ok"]?.boolValue == true {
            return .success(
              id,
              item: JSON.obj([
                "title": o["title"]?.stringValue,
                "outcome": o["was_in_recently_deleted"]?.boolValue == true ? "deleted_permanently" : "moved_to_recently_deleted",
              ]))
          }
          return .failure(id, scriptError(o))
        }
        let ok = results.filter(\.ok).count
        return .results(results, summary: "Deleted \(ok) note\(ok == 1 ? "" : "s") (moved to Recently Deleted), \(results.count - ok) failed")
      }
    ])

  /// Converts a per-item script error object into a `ToolError`.
  static func scriptError(_ o: JSON) -> ToolError {
    let message = o["message"]?.stringValue ?? "Script error"
    if let num = o["number"]?.intValue, num != 0 {
      return Scripting.mapError([NSAppleScript.errorNumber: num, NSAppleScript.errorMessage: message] as NSDictionary)
    }
    return ToolError(ErrorCode(rawValue: o["code"]?.stringValue ?? "") ?? .appError, message)
  }
}
