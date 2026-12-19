import CryptoKit
import Darwin
import Foundation
import MacMCPCore

/// Serializes publication across clients. Awaiting approval releases the actor, so
/// every commit checks the captured versions, grants and destination again.
actor FileChanges {
  static let shared = FileChanges()

  private struct Receipt {
    let fingerprint: Data
    let config: Config
    let result: ToolResult
    let date = Date()
  }
  private var receipts: [String: Receipt] = [:]
  private var pending = Set<String>()

  func run(_ args: Args, _ ctx: ToolContext) async throws -> ToolResult {
    let config = ctx.config
    let action = ctx.actionName
    let policy = config.fileChangePolicy(tool: ctx.toolName, action: action)
    guard policy != "deny" else { throw FileAccess.denied }
    try config.checkFileGrants()
    let dry = try args.bool("dry_run") ?? false
    let key = dry ? nil : try args.string("request_id")
    let request: JSON = ["tool": .string(ctx.toolName), "action": .string(action), "arguments": .object(args.raw)]
    let fingerprint = Data(SHA256.hash(data: request.data()))
    if let key {
      guard !key.isEmpty else { throw ToolError.invalid("Empty request_id") }
      receipts = receipts.filter { $0.value.date.timeIntervalSinceNow > -86400 }
      if let receipt = receipts[key] {
        guard receipt.config == config, receipt.fingerprint == fingerprint else {
          throw ToolError(.conflict, "request_id already used with different parameters or grants")
        }
        return receipt.result
      }
      guard pending.insert(key).inserted else { throw ToolError(.conflict, "Request is already in progress") }
    }
    defer { if let key { pending.remove(key) } }
    let access = try FileAccess(config)
    // A replacement diff includes the old contents. Honor read policy even on
    // previews, before preparing a plan or revealing whether a string matches.
    if ["write", "append", "edit"].contains(action) {
      guard config.tools.contains(where: { ["files", "all", "files_read"].contains($0) }) else { throw FileAccess.denied }
      let readPolicy = config.policy["files_read.read"] ?? config.policy["files_read"] ?? "allow"
      guard readPolicy != "deny" else { throw FileAccess.denied }
      if readPolicy == "confirm" {
        let target = try FileTarget(args.requiredString("path"), intent: .write, access: access)
        _ = try target.required(args.requiredString("if_version"))
        try await ctx.requireConfirmation("Read file to prepare an edit preview?\n\(JSON.string(target.path).encoded())")
        try config.checkFileGrants()
      }
    }
    let plans = try FileChange.prepare(action, args: args, access: access)
    let preview = plans.map(\.preview)
    if dry {
      return ToolResult(["dry_run": true, "items": .array(preview)])
    }
    if policy == "confirm" {
      let message = JSON.array(preview).encoded(pretty: true)
      guard message.utf8.count <= 32768 else { throw ToolError.invalid("Approval preview too large. Split the request.") }
      try await ctx.requireConfirmation("Approve this file operation?\n\(message)")
    }
    try config.checkFileGrants()
    // Check the whole batch before the first change. Later I/O failures are reported per item.
    for plan in plans { try plan.verify(access) }
    var results: [JSON] = []
    for plan in plans {
      do {
        try config.checkFileGrants()
        let item: JSON
        if action == "reveal" {
          try await plan.target.required().reveal()
          item = plan.preview
        } else if action == "download" {
          item = try await plan.target.required().download(access, context: ctx)
        } else {
          item = try plan.apply(access, config)
        }
        results.append(item.merging(["ok": true]))
      } catch {
        if results.isEmpty { throw error }
        results.append(.obj(["path": plan.target.path, "ok": false, "error": error.asToolError.json]))
        break
      }
    }
    let failed = results.contains { $0["ok"] == false }
    var result = ToolResult(["dry_run": false, "items": .array(results), "not_attempted": .from(plans.count - results.count)])
    result.isError = failed
    if let key {
      if receipts.count >= 512, let oldest = receipts.min(by: { $0.value.date < $1.value.date }) {
        receipts.removeValue(forKey: oldest.key)
      }
      receipts[key] = Receipt(fingerprint: fingerprint, config: config, result: result)
    }
    return result
  }
}

private struct FileChange {
  let action: String
  let target: FileTarget
  var destination: FileTarget?
  var tree: FileTreeChange?
  var edit: FileEdit?
  var tags: [String]?

  var preview: JSON {
    JSON.obj([
      "action": action, "path": target.path, "destination": destination?.path,
      "tags": tags,
      "version": target.existing?.version, "items": tree?.versions.count, "bytes": tree?.bytes,
      "diff": edit?.diff, "diff_truncated": edit?.truncated, "new_size": edit?.bytes.count,
    ])
  }

  static func prepare(_ action: String, args: Args, access: FileAccess) throws -> [FileChange] {
    if let values = try args.array("items") {
      var paths: [String] = []
      return try values.map { raw in
        guard let pair = raw.objectValue, Set(pair.keys).isSubset(of: ["path", "destination", "if_version"]) else {
          throw ToolError.invalid("Each item needs path and destination, with optional if_version")
        }
        let plan = try make(action, args: Args(pair), access: access)
        guard let destination = plan.destination else { throw ToolError.invalid("Missing destination") }
        for path in [plan.target.path.lowercased(), destination.path.lowercased()] {
          guard !paths.contains(where: { FileAccess.contains(path, in: $0) || FileAccess.contains($0, in: path) }) else {
            throw ToolError.invalid("Batch paths must be independent")
          }
          paths.append(path)
        }
        return plan
      }
    }
    return [try make(action, args: args, access: access)]
  }

  static func make(_ action: String, args: Args, access: FileAccess) throws -> FileChange {
    let path = try args.requiredString("path")
    let intent: FileTarget.Intent = action == "copy" ? .source : (["move", "trash"].contains(action) ? .remove : .write)
    let target = try FileTarget(path, intent: intent, access: access, metadataOnly: action == "download")
    var plan = FileChange(action: action, target: target)
    switch action {
    case "mkdir": try target.requireMissing()
    case "reveal", "download": _ = try target.required()
    case "tag":
      _ = try target.required(args.requiredString("if_version"))
      guard let tags = try args.stringArray("tags"), Set(tags).count == tags.count,
        tags.allSatisfy({
          !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.utf8.count <= 255
            && $0.rangeOfCharacter(from: .controlCharacters) == nil
        })
      else {
        throw ToolError.invalid("Expected unique, nonempty Finder tags without control characters")
      }
      plan.tags = tags
    case "copy", "move", "trash":
      let source = try target.required(args.string("if_version"))
      if action != "trash" {
        let dest = try FileTarget(args.requiredString("destination"), intent: .write, access: access)
        try dest.requireMissing()
        if source.directory && FileAccess.contains(dest.path.lowercased(), in: source.path.lowercased()) {
          throw ToolError.invalid("Destination is inside the source")
        }
        if action == "move" && source.info.st_dev != dest.parent.entry.info.st_dev {
          throw ToolError.unsupported("Moves must stay on one volume")
        }
        plan.destination = dest
      }
      plan.tree = try FileTreeChange(source: target, access: access, copying: action == "copy")
    default:
      plan.edit = try FileEdit(action: action, target: target, args: args, access: access)
    }
    return plan
  }

  func verify(_ access: FileAccess) throws {
    if let tree { try tree.verify(source: target, access: access) } else { try target.verify(access) }
    try destination?.verify(access)
  }

  func apply(_ access: FileAccess, _ config: Config) throws -> JSON {
    switch action {
    case "mkdir":
      try target.verify(access)
      guard mkdirat(target.parent.fd, target.name, 0o700) == 0 else { throw FileTarget.error("Create directory") }
    case "copy", "move":
      guard let tree, let destination else { throw ToolError.invalid("Missing transfer plan") }
      if action == "copy" {
        try tree.copy(from: target, to: destination, access: access, config: config)
      } else {
        try tree.move(from: target, to: destination, access: access)
      }
    case "tag":
      guard let tags else { throw ToolError.invalid("Missing tags") }
      try target.required().setTags(tags)
    case "trash":
      guard let tree else { throw ToolError.invalid("Missing trash plan") }
      try tree.trash(target, access: access)
      return preview.merging(["trashed": true])
    default:
      guard let edit else { throw ToolError.invalid("Missing text change") }
      try edit.commit(to: target, access: access)
    }
    let output = destination ?? target
    let updated = try? access.child(output.name, in: output.parent)
    return preview.merging(["item": updated?.json, "verified": .bool(updated != nil)])
  }
}
