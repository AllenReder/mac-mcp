import MacMCPCore

extension FilesTools {
  private static let common: [Param] = [
    Param("path", .string, "Absolute or ~/ path under a granted folder", maxLength: 1024),
    .ifVersion,
    Param("dry_run", .boolean, "Preview without applying or requesting approval"),
    Param("request_id", .string, "Unique retry key for this exact operation", maxLength: 128),
  ]

  private static let change: ActionHandler = { args, ctx in try await FileChanges.shared.run(args, ctx) }

  static let write = ToolSpec(
    name: "files_write", title: "Change Local Files",
    description: """
      Change local files under explicit write grants. Preview with dry_run. Use the current version from files_read stat or read.
      Use a new request_id for each change and reuse it only for an identical retry. Copy and move never overwrite.
      Moving also requires a delete grant on the source. For a batch, use items instead of path and destination.
      """,
    group: "files", annotation: .W,
    params: common + [
      Param("content", .string, "UTF-8 text, resulting file up to 1 MiB", maxLength: 1_048_576),
      Param("old_text", .string, "Exact text occurring once", maxLength: 1_048_576),
      Param("new_text", .string, "Replacement, possibly empty", maxLength: 1_048_576),
      Param("destination", .string, "Full new path, including name", maxLength: 1024),
      Param("items", .array(.object), "Independent {path,destination,if_version?} pairs", minItems: 1, maxItems: 16),
      Param("tags", .array(.string), "Replace Finder tags. Empty clears all tags.", maxItems: 32),
    ],
    actions: [
      ActionSpec(
        "create", "Create a new text file", required: ["path", "content"], optional: ["dry_run", "request_id"],
        effect: .create, confirm: .inHandler, handler: change),
      ActionSpec(
        "mkdir", "Create one directory under an existing directory", required: ["path"], optional: ["dry_run", "request_id"],
        effect: .create, confirm: .inHandler, handler: change),
      ActionSpec(
        "write", "Replace existing UTF-8 text", required: ["path", "content", "if_version"], optional: ["dry_run", "request_id"],
        effect: .modify, confirm: .inHandler, handler: change),
      ActionSpec(
        "append", "Append to existing UTF-8 text", required: ["path", "content", "if_version"],
        optional: ["dry_run", "request_id"],
        effect: .modify, confirm: .inHandler, handler: change),
      ActionSpec(
        "edit", "Replace a unique literal match", required: ["path", "old_text", "new_text", "if_version"],
        optional: ["dry_run", "request_id"], effect: .modify, confirm: .inHandler, handler: change),
      transfer("copy", "Copy from a read grant to a write grant"),
      transfer("move", "Move or rename an item on the same volume"),
      ActionSpec(
        "tag", "Replace Finder tags", required: ["path", "tags", "if_version"], optional: ["dry_run", "request_id"],
        effect: .modify, confirm: .inHandler, handler: change),
      ActionSpec(
        "reveal", "Show the selected item in Finder", required: ["path"], optional: ["dry_run", "request_id"],
        effect: .modify, confirm: .inHandler, handler: change),
      ActionSpec(
        "download", "Request an iCloud download with approval", required: ["path"], optional: ["dry_run", "request_id"],
        effect: .modify, confirm: .inHandler, handler: change),
    ])

  private static func transfer(_ action: String, _ summary: String) -> ActionSpec {
    ActionSpec(
      action, summary, required: ["path|items", "destination|items"], optional: ["if_version", "dry_run", "request_id"],
      exclusive: [["path", "items"], ["destination", "items"], ["if_version", "items"]],
      effect: action == "copy" ? .create : .modify, confirm: .inHandler, handler: change)
  }

  static let delete = ToolSpec(
    name: "files_delete", title: "Move Local Files to Trash",
    description: "Move to the macOS Trash with confirmation. A separate delete grant is required. Never permanently deletes.",
    group: "files", annotation: .W, params: common,
    actions: [
      ActionSpec(
        "trash", "Move one file or folder to Trash", required: ["path"], optional: ["if_version", "dry_run", "request_id"],
        effect: .remove, confirm: .inHandler, handler: change)
    ])
}
