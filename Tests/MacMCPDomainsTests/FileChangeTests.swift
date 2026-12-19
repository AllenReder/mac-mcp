import Foundation
import Testing

@testable import MacMCPCore
@testable import MacMCPDomains

private struct Answer: Confirmer {
  var action: @Sendable () -> ConfirmOutcome
  func confirm(title: String, message: String) async -> ConfirmOutcome { action() }
}

private final class Changes {
  let root: URL
  let out: URL
  var config: Config
  let registry = ToolRegistry(tools: AllTools.make())

  init() throws {
    root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    out = root.appendingPathComponent("out")
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    config = try Config.parse(
      """
      tools = ["files"]
      [filesystem]
      enabled = true
      read_roots = ["\(root.path)"]
      write_roots = ["\(out.path)"]
      delete_roots = ["\(out.path)"]
      exclude = ["*.secret"]
      """)
  }
  deinit { try? FileManager.default.removeItem(at: root) }
  func path(_ name: String) -> JSON { .string(out.appendingPathComponent(name).path) }
  func version(_ name: String) throws -> JSON {
    .string(try FileAccess(config).openPath(out.appendingPathComponent(name).path).entry.version)
  }
  func run(_ action: String, _ fields: [String: JSON], answer: Answer? = nil) async throws -> JSON {
    let tool = action == "trash" ? "files_delete" : "files_write"
    let result = await registry.call(
      name: tool, arguments: fields.merging(["action": .string(action)]) { _, n in n },
      config: config
    ) { t, a in
      ToolContext(config: config, toolName: t.name, actionName: a.name, confirmer: answer, permissions: nil, progress: nil)
    }
    return try #require(result?.structured)
  }
}

@Test func filesWriteGrantsAndPreview() async throws {
  let f = try Changes()
  let readonly = try Config.parse("tools=[\"all\"]\n[filesystem]\nenabled=true\nread_roots=[\"~\"]")
  #expect(f.registry.exposedTools(config: readonly).filter { $0.group == "files" }.map(\.name) == ["files_read"])
  #expect(throws: ToolError.self) { try Config.parse("[filesystem]\nread_roots=[\"/tmp/foo\"]\nwrite_roots=[\"/tmp/foobar\"]") }
  let create: [String: JSON] = ["path": f.path("new"), "content": "hello"]
  for name in [f.root.appendingPathComponent("bad").path, f.out.appendingPathComponent(".env").path] {
    let denied = try await f.run("create", ["path": .string(name), "content": "x"])
    #expect(denied["error"]?["code"] == "PERMISSION_DENIED")
  }
  let preview = try await f.run("create", create.merging(["dry_run": true]) { _, n in n })
  #expect(preview["dry_run"] == true)
  let declined = try await f.run("create", create, answer: Answer { .declined })
  #expect(declined["error"]?["code"] == "PERMISSION_DENIED")
  #expect(!FileManager.default.fileExists(atPath: f.out.appendingPathComponent("new").path))
  let created = try await f.run("create", create, answer: Answer { .accepted })
  #expect(created["items"]?.arrayValue?.first?["ok"] == true)
  let clash = try await f.run("create", create)
  #expect(clash["error"]?["code"] == "CONFLICT")
}

@Test func filesEditDiffAndRetry() async throws {
  let f = try Changes()
  let url = f.out.appendingPathComponent("notes")
  try Data("before\r\nold\r\nend".utf8).write(to: url)
  try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: url.path)
  var args: [String: JSON] = [
    "path": f.path("notes"), "if_version": try f.version("notes"), "old_text": "old",
    "new_text": "new", "dry_run": true, "request_id": .string(UUID().uuidString),
  ]
  let preview = try await f.run("edit", args)
  let diff = try #require(preview["items"]?.arrayValue?.first?["diff"]?.stringValue)
  #expect(diff.contains("-old\r\n+new\r\n"))
  #expect(try String(contentsOf: url, encoding: .utf8) == "before\r\nold\r\nend")
  args["dry_run"] = nil
  let one = try await f.run("edit", args, answer: Answer { .accepted })
  let two = try await f.run("edit", args)
  #expect(one == two && one["error"] == nil)
  #expect(try String(contentsOf: url, encoding: .utf8) == "before\r\nnew\r\nend")
  let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
  #expect(attributes[.posixPermissions] as? Int == 0o640)
  args["new_text"] = "different"
  let reused = try await f.run("edit", args)
  #expect(reused["error"]?["code"] == "CONFLICT")
  args["request_id"] = nil
  let stale = try await f.run("edit", args)
  #expect(stale["error"]?["code"] == "CONFLICT")
}

@Test func filesAppendAndReplaceAreVersioned() async throws {
  let f = try Changes()
  f.config.policy["files_write"] = "allow"
  let file = f.out.appendingPathComponent("a")
  try Data("aaa".utf8).write(to: file)
  let ambiguous = try await f.run(
    "edit", ["path": f.path("a"), "old_text": "aa", "new_text": "", "if_version": try f.version("a")])
  #expect(ambiguous["error"]?["code"] == "CONFLICT")
  for action in ["append", "write"] {
    let result = try await f.run(action, ["path": f.path("a"), "content": "z", "if_version": try f.version("a")])
    #expect(result["error"] == nil)
    #expect(try String(contentsOf: file, encoding: .utf8) == (action == "append" ? "aaaz" : "z"))
  }
  let denied = try await f.run("append", ["path": f.path("a"), "content": "x"])
  #expect(denied["error"]?["code"] == "INVALID_ARGUMENT")
}

@Test func filesRevalidateAfterApproval() async throws {
  let f = try Changes()
  let file = f.out.appendingPathComponent("a")
  try Data("old".utf8).write(to: file)
  let change = try await f.run(
    "write", ["path": f.path("a"), "if_version": try f.version("a"), "content": "new"],
    answer: Answer {
      try? Data("external change".utf8).write(to: file, options: .atomic)
      return .accepted
    })
  #expect(change["error"]?["code"] == "CONFLICT")
  #expect(try String(contentsOf: file, encoding: .utf8) == "external change")
  let cfg = f.root.appendingPathComponent("config.toml")
  try Data("tools=[\"files\"]\n[filesystem]\nenabled=true\nread_roots=[\"\(f.root.path)\"]\nwrite_roots=[\"\(f.out.path)\"]".utf8)
    .write(to: cfg)
  f.config = try Config.load(from: cfg.path)
  let revoked = try await f.run(
    "mkdir", ["path": f.path("cancelled")],
    answer: Answer {
      try? Data("tools=[]".utf8).write(to: cfg)
      return .accepted
    })
  #expect(revoked["error"]?["code"] == "PERMISSION_DENIED")
  #expect(!FileManager.default.fileExists(atPath: f.out.appendingPathComponent("cancelled").path))
}

@Test func filesCopyMoveAndBatchPreflight() async throws {
  let f = try Changes()
  f.config.policy["files_write"] = "allow"
  let original = f.root.appendingPathComponent("source")
  try FileManager.default.createDirectory(at: original, withIntermediateDirectories: false)
  try Data("contents".utf8).write(to: original.appendingPathComponent("a"))
  let pair: [String: JSON] = ["path": .string(original.path), "destination": f.path("copy")]
  let forbidden = try await f.run("move", pair)
  #expect(forbidden["error"]?["code"] == "PERMISSION_DENIED")
  let copied = try await f.run("copy", pair)
  #expect(copied["error"] == nil)
  let move = try await f.run("move", ["path": f.path("copy"), "destination": f.path("renamed")])
  #expect(move["error"] == nil)
  #expect(try String(contentsOf: f.out.appendingPathComponent("renamed/a"), encoding: .utf8) == "contents")
  let pairs: JSON = [
    ["path": f.path("renamed/a"), "destination": f.path("one")],
    ["path": f.path("missing"), "destination": f.path("two")],
  ]
  let batch = try await f.run("copy", ["items": pairs])
  #expect(batch["error"] != nil)
  #expect(!FileManager.default.fileExists(atPath: f.out.appendingPathComponent("one").path))
}

@Test func filesNeverCarryExcludedChildrenOrTrashRoots() async throws {
  let f = try Changes()
  let folder = f.out.appendingPathComponent("folder")
  try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
  try Data().write(to: folder.appendingPathComponent("private.secret"))
  for action in ["move", "copy", "trash"] {
    var args: [String: JSON] = ["path": f.path("folder"), "dry_run": true]
    if action != "trash" { args["destination"] = f.path("new") }
    let denied = try await f.run(action, args)
    #expect(denied["error"]?["code"] == "PERMISSION_DENIED")
  }
  let denied = try await f.run("trash", ["path": .string(f.out.path), "dry_run": true])
  #expect(denied["error"]?["code"] == "PERMISSION_DENIED")
}

@Test func filesTrashRequiresApprovalAndNeverClobbers() async throws {
  let f = try Changes()
  f.config.policy["files_delete"] = "allow"
  let source = f.out.appendingPathComponent("sample")
  try Data("sample".utf8).write(to: source)
  let refused = try await f.run("trash", ["path": f.path("sample")])
  #expect(refused["error"]?["code"] == "CONFIRMATION_REQUIRED")
  let access = try FileAccess(f.config)
  let target = try FileTarget(source.path, intent: .remove, access: access)
  let tree = try FileTreeChange(source: target, access: access, copying: false)
  let trash = f.root.appendingPathComponent("mock-trash")
  #expect(throws: ToolError.self) { try tree.moveToTrash(target, access: access, directory: trash) }
  #expect(FileManager.default.fileExists(atPath: source.path))
  try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: false)
  try Data("existing".utf8).write(to: trash.appendingPathComponent("sample"))
  try tree.moveToTrash(target, access: access, directory: trash)
  #expect(!FileManager.default.fileExists(atPath: source.path))
  #expect(try FileManager.default.contentsOfDirectory(atPath: trash.path).count == 2)
  #expect(try String(contentsOf: trash.appendingPathComponent("sample"), encoding: .utf8) == "existing")
}

@Test func filesNativeActionPolicyAndLocalStatus() async throws {
  let f = try Changes()
  let url = f.out.appendingPathComponent("item")
  try Data("content".utf8).write(to: url)
  let access = try FileAccess(f.config)
  let entry = try access.metadata(url.path)
  #expect(entry.local)
  var placeholderInfo = entry.info
  placeholderInfo.st_flags |= UInt32(SF_DATALESS)
  let placeholder = FileEntry(path: entry.path, info: placeholderInfo)
  #expect(placeholder.json["local"] == false)
  let parent = try access.openPath(f.out.path)
  #expect(throws: ToolError.self) { try access.openChild(placeholder, in: parent) }
  f.config.policy["files_write"] = "allow"
  let preview = try await f.run("download", ["path": f.path("item"), "dry_run": true])
  #expect(preview["dry_run"] == true)
  let missing = try await f.run("download", ["path": f.path("item")])
  #expect(missing["error"]?["code"] == "CONFIRMATION_REQUIRED")
  let local = try await f.run("download", ["path": f.path("item")], answer: Answer { .accepted })
  #expect(local["error"]?["code"] == "UNSUPPORTED")
  let noUI = try await f.run("reveal", ["path": f.path("item")])
  #expect(noUI["error"]?["code"] == "UNSUPPORTED")
  let invalid = try await f.run("tag", ["path": f.path("item"), "tags": ["a", "a"], "if_version": try f.version("item")])
  #expect(invalid["error"]?["code"] == "INVALID_ARGUMENT")
}

@Test func filesRoundTripFinderTags() async throws {
  let f = try Changes()
  let file = f.out.appendingPathComponent("document")
  try Data("example".utf8).write(to: file)
  let version = try f.version("document")
  let result = try await f.run(
    "tag", ["path": f.path("document"), "if_version": version, "tags": ["mac-mcp-test"]],
    answer: Answer { .accepted })
  if result["error"]?["code"] == "UNSUPPORTED" { return }
  #expect(result["error"] == nil)
  let entry = try FileAccess(f.config).metadata(file.path)
  let metadata = try entry.finderMetadata()
  #expect(metadata["tags"]?.arrayValue?.contains("mac-mcp-test") == true)
  #expect(try String(contentsOf: file, encoding: .utf8) == "example")
}

@Test func filesEditPreviewHonorsReadPolicy() async throws {
  let f = try Changes()
  let file = f.out.appendingPathComponent("a")
  try Data("not for the preview".utf8).write(to: file)
  let fields: [String: JSON] = ["path": f.path("a"), "content": "new", "if_version": try f.version("a"), "dry_run": true]
  for policy in ["deny", "confirm"] {
    f.config.policy["files_read.read"] = policy
    let result = try await f.run("write", fields)
    #expect(result["error"] != nil)
    #expect(!result.encoded().contains("not for the preview"))
  }
  #expect(try String(contentsOf: file, encoding: .utf8) == "not for the preview")
}

@Test func filesBatchCopyAndMoveProtectIndependentPaths() async throws {
  let f = try Changes()
  let a = f.out.appendingPathComponent("a")
  let b = f.out.appendingPathComponent("b")
  try Data("one".utf8).write(to: a)
  try Data("two".utf8).write(to: b)
  let pairs: JSON = [
    ["path": f.path("a"), "destination": f.path("first")], ["path": f.path("b"), "destination": f.path("second")],
  ]
  let preview = try await f.run("copy", ["items": pairs, "dry_run": true])
  #expect(preview["items"]?.arrayValue?.count == 2)
  let key = JSON.string(UUID().uuidString)
  let copy = try await f.run("copy", ["items": pairs, "request_id": key], answer: Answer { .accepted })
  #expect(copy["items"]?.arrayValue?.allSatisfy { $0["ok"] == true } == true)
  #expect(try String(contentsOf: f.out.appendingPathComponent("second"), encoding: .utf8) == "two")
  let mismatch = try await f.run("move", ["items": pairs, "request_id": key])
  #expect(mismatch["error"]?["code"] == "CONFLICT")
  let overlapping: JSON = [
    ["path": f.path("a"), "destination": f.path("result")], ["path": f.path("b"), "destination": f.path("result")],
  ]
  let invalid = try await f.run("move", ["items": overlapping, "dry_run": true])
  #expect(invalid["error"]?["code"] == "INVALID_ARGUMENT")
}

@Test func filesRejectReplacedDestinationParentAndCleanFailedStaging() async throws {
  let f = try Changes()
  let folder = f.out.appendingPathComponent("child")
  let outside = f.root.appendingPathComponent("outside")
  let saved = f.out.appendingPathComponent("saved")
  let fm = FileManager.default
  try fm.createDirectory(at: folder, withIntermediateDirectories: false)
  try fm.createDirectory(at: outside, withIntermediateDirectories: false)
  let target = try FileTarget(folder.appendingPathComponent("new").path, intent: .write, access: FileAccess(f.config))
  let access = try FileAccess(f.config)
  #expect(throws: ToolError.self) {
    try target.stageFile(access) { _ in throw ToolError.app("Simulated failure") }
  }
  #expect(try fm.contentsOfDirectory(atPath: folder.path).isEmpty)
  let result = try await f.run(
    "create", ["path": f.path("child/new"), "content": "content"],
    answer: Answer {
      try? FileManager.default.moveItem(at: folder, to: saved)
      try? FileManager.default.createSymbolicLink(at: folder, withDestinationURL: outside)
      return .accepted
    })
  #expect(result["error"] != nil)
  #expect(try fm.contentsOfDirectory(atPath: outside.path).isEmpty)
  #expect(try fm.contentsOfDirectory(atPath: saved.path).isEmpty)
}

@Test func filesCloudDownloadOfflineAndMaterialized() async throws {
  struct Cloud: CloudFileManager {
    let offline: Bool
    func isUbiquitousItem(at url: URL) -> Bool { true }
    func startDownloadingUbiquitousItem(at url: URL) throws {
      if offline { throw URLError(.notConnectedToInternet) }
    }
  }
  let f = try Changes()
  let file = f.out.appendingPathComponent("cloud")
  try Data("local".utf8).write(to: file)
  let access = try FileAccess(f.config)
  let local = try access.metadata(file.path)
  var info = local.info
  info.st_flags |= UInt32(SF_DATALESS)
  let evicted = FileEntry(path: local.path, info: info)
  let ctx = ToolContext(
    config: f.config, toolName: "files_write", actionName: "download", confirmer: nil, permissions: nil, progress: nil)
  let cached = try await local.download(access, context: ctx, cloud: Cloud(offline: true))
  #expect(cached["status"] == "available")
  await #expect(throws: ToolError.self) {
    try await evicted.download(access, context: ctx, cloud: Cloud(offline: true))
  }
  let downloaded = try await evicted.download(access, context: ctx, cloud: Cloud(offline: false))
  #expect(downloaded["status"] == "available")
  let cancelled = Task {
    withUnsafeCurrentTask { $0?.cancel() }
    return try await evicted.download(access, context: ctx, cloud: Cloud(offline: false))
  }
  await #expect(throws: CancellationError.self) { try await cancelled.value }
}
