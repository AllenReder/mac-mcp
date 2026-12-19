import Darwin
import Foundation
import Testing

@testable import MacMCPCore
@testable import MacMCPDomains

private let filesRegistry = ToolRegistry(tools: AllTools.make())

private func call(_ config: Config, _ action: String, _ fields: [String: JSON] = [:]) async throws -> JSON {
  let arguments = fields.merging(["action": .string(action)]) { _, new in new }
  let result = await filesRegistry.call(name: "files_read", arguments: arguments, config: config) { t, a in
    ToolContext(config: config, toolName: t.name, actionName: a.name, confirmer: nil, permissions: nil, progress: nil)
  }
  return try #require(result?.structured)
}

private final class Fixture {
  let base: URL
  let root: URL
  var config: Config

  init() throws {
    base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    root = base.appendingPathComponent("shared")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    config = try Config.parse(
      """
      tools = ["files"]
      [filesystem]
      enabled = true
      read_roots = ["\(root.path)"]
      exclude = ["**/private/**", "**/*.log"]
      """)
  }

  deinit { try? FileManager.default.removeItem(at: base) }

  func path(_ name: String = "") -> JSON { .string(root.appendingPathComponent(name).path) }

  @discardableResult
  func write(_ name: String, _ text: String) throws -> URL {
    let url = root.appendingPathComponent(name)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
    return url
  }
}

@Test func filesAreOptInAndRespectActionPolicy() async throws {
  let f = try Fixture()
  for raw in [
    "tools = [\"all\"]\nexperimental = true\n[files]\nroots = [\"~\"]",
    "tools = [\"files_read\"]\n[filesystem]\nread_roots = [\"~\"]",
    "tools = [\"files\"]\n[filesystem]\nenabled = true",
    "tools = [\"default\"]\n[filesystem]\nenabled = true\nread_roots = [\"~\"]",
  ] {
    let config = try Config.parse(raw)
    #expect(!filesRegistry.exposedTools(config: config).contains { $0.name == "files_read" })
    let result = try await call(config, "roots")
    #expect(result["error"]?["code"] == "DISABLED_BY_CONFIG")
  }
  f.config.policy["files_read.read"] = "deny"
  let list = filesRegistry.listJSON(config: f.config)
  let actions = list.arrayValue?.first?["inputSchema"]?["properties"]?["action"]?["enum"]?.arrayValue
  #expect(actions?.contains("read") == false)
  let denied = try await call(f.config, "read", ["path": f.path("any")])
  #expect(denied["error"]?["code"] == "DISABLED_BY_CONFIG")
  let roots = try await call(f.config, "roots")
  let expected = try FilesystemConfig.absolutePath(f.root.path)
  #expect(roots["items"]?.arrayValue?.first?["path"] == .string(expected))
}

@Test func filesConfigRejectsInvalidSettingsAndRevokesOnInvalidReload() throws {
  for raw in [
    "enabled = 1", "show_hidden = 1", "read_roots = [1]", "read_roots = [\"../shared\"]",
    "read_roots = [\"/tmp/../secret\"]", "read_roots = [\"/\"]", "unknown = true",
    "exclude = \"*.txt\"", "exclude = [\"dir/file\"]",
  ] {
    #expect(throws: ToolError.self) { try Config.parse("[filesystem]\n" + raw) }
  }
  let f = try Fixture()
  let path = try f.write(
    "settings.toml",
    """
    tools = ["all"]
    [filesystem]
    enabled = true
    read_roots = ["\(f.root.path)"]
    """)
  let provider = ConfigProvider(path: path.path)
  #expect(provider.current.filesystem.canRead)
  #expect(throws: ToolError.self) { try FileAccess(provider.current).openPath(path.path) }
  try "invalid".write(to: path, atomically: true, encoding: .utf8)
  try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(2)], ofItemAtPath: path.path)
  #expect(provider.reloadIfChanged())
  #expect(!provider.current.filesystem.canRead)
  #expect(provider.lastError != nil)
}

@Test func filesDenyUnsafeComponentsLinksAndSpecialFiles() async throws {
  let f = try Fixture()
  let outside = f.base.appendingPathComponent("shared2")
  try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
  let file = outside.appendingPathComponent("secret.txt")
  try Data("secret".utf8).write(to: file)
  try FileManager.default.createSymbolicLink(at: f.root.appendingPathComponent("link"), withDestinationURL: outside)
  try FileManager.default.createSymbolicLink(at: f.root.appendingPathComponent("alias"), withDestinationURL: file)
  try FileManager.default.linkItem(at: file, to: f.root.appendingPathComponent("hard"))
  #expect(mkfifo(f.root.appendingPathComponent("pipe").path, 0o600) == 0)
  for name in [".hidden", "PRIVATE/secret.txt", "details.LOG", "credentials.pem", ".ssh/key"] {
    try f.write(name, "secret")
  }
  let access = try FileAccess(f.config)
  for path in [
    file.path, f.root.path + "/../shared2/secret.txt", f.root.path + "/a\u{0}b",
    f.root.path + "/link/secret.txt", f.root.path + "/alias", f.root.path + "/hard",
    f.root.path + "/pipe", f.root.path + "/.hidden", f.root.path + "/PRIVATE/secret.txt",
    f.root.path + "/details.LOG", f.root.path + "/credentials.pem", f.root.path + "/.ssh/key",
  ] {
    #expect(throws: ToolError.self) { try access.openPath(path) }
  }
  for action in ["list", "tree", "search", "grep"] {
    var args = ["path": f.path()]
    if action == "grep" { args["query"] = "secret" }
    let result = try await call(f.config, action, args)
    #expect(result["items"] == [])
    #expect(!result.encoded().contains("secret"))
  }
}

@Test func filesUseTheCheckedDescriptorAfterReplacement() throws {
  let f = try Fixture()
  let url = try f.write("file", "original")
  let access = try FileAccess(f.config)
  let parent = try access.openPath(f.root.path)
  let old = try access.child("file", in: parent)
  let opened = try access.openChild(old, in: parent)
  try FileManager.default.moveItem(at: url, to: f.root.appendingPathComponent("moved"))
  try f.write("file", "replacement")
  #expect(throws: ToolError.self) { try access.openChild(old, in: parent) }
  let bytes = try FileText.bytes(opened, at: 0, count: 100)
  #expect(String(decoding: bytes, as: UTF8.self) == "original")
}

@Test func filesBrowseSortPageAndBoundDepth() async throws {
  let f = try Fixture()
  try f.write("a/sub/nested", "inside")
  try f.write("b", "1")
  try f.write("café.txt", "abc")
  var args: [String: JSON] = ["path": f.path(), "limit": 1, "order": "desc"]
  let first = try await call(f.config, "list", args)
  #expect(first["items"]?.arrayValue?.first?["name"] == "café.txt")
  args["cursor"] = .string(try #require(first["next_cursor"]?.stringValue))
  let second = try await call(f.config, "list", args)
  #expect(second["items"]?.arrayValue?.first?["name"] == "b")
  let tree = try await call(f.config, "tree", ["path": f.path(), "depth": 2])
  #expect(tree["items"]?.arrayValue?.count == 4)
  #expect(!tree.encoded().contains("nested"))
  let stat = try await call(f.config, "stat", ["path": f.path("café.txt")])
  #expect(stat["item"]?["size"] == 3)
  #expect(stat["item"]?["version"] != nil)
}

@Test func filesTextReadsLinesAndDetectsChanges() async throws {
  let f = try Fixture()
  try f.write("test", "one\r\ntwo\nthree")
  let first = try await call(f.config, "read", ["path": f.path("test"), "offset": 2, "limit": 1])
  #expect(first["text"] == "two\n")
  let next = try #require(first["next_cursor"])
  let last = try await call(f.config, "read", ["path": f.path("test"), "cursor": next])
  #expect(last["text"] == "three")
  #expect(last["total_lines"] == 3)
  #expect(last["next_cursor"] == nil)
  try f.write("test", "changed")
  let stale = try await call(f.config, "read", ["path": f.path("test"), "cursor": next])
  #expect(stale["error"]?["code"] == "CONFLICT")
  try f.write("empty", "")
  let empty = try await call(f.config, "read", ["path": f.path("empty")])
  #expect(empty["text"] == "" && empty["total_lines"] == 0)
  for (name, data) in [("nul", Data([0])), ("binary", Data([0xff]))] {
    try data.write(to: f.root.appendingPathComponent(name))
    let result = try await call(f.config, "read", ["path": f.path(name)])
    #expect(result["error"]?["code"] == "UNSUPPORTED")
  }
}

@Test func filesReadLongLinesWithoutSplittingUnicodeOrCRLF() async throws {
  let f = try Fixture()
  for suffix in ["🚀\nend", "\r\nend"] {
    let prefix = String(repeating: "a", count: FileText.pageBytes - 1)
    try f.write("long", prefix + suffix)
    let first = try await call(f.config, "read", ["path": f.path("long")])
    #expect(first["text"]?.stringValue?.utf8.count == FileText.pageBytes - 1)
    let cursor = try #require(first["next_cursor"])
    let last = try await call(f.config, "read", ["path": f.path("long"), "cursor": cursor])
    #expect(last["text"] == .string(suffix))
    #expect(last["total_lines"] == 2)
  }
}

@Test func filesSearchFiltersAndRechecksIndexEntries() async throws {
  let f = try Fixture()
  let match = try f.write("sub/Ticket.TXT", "yes")
  let excluded = try f.write("sub/private/ticket.txt", "no")
  let sibling = try f.write("sibling/ticket.txt", "no")
  try f.write("sub/ticket.json", "no")
  try f.write("sub/ticket2.txt", "larger")
  let args: [String: JSON] = [
    "path": f.path("sub"), "query": "ticket", "extensions": ["txt"], "min_size": 2, "max_size": 3,
    "modified_after": "2000-01-01", "created_before": "2100-01-01",
  ]
  let result = try await call(f.config, "search", args)
  #expect(result["items"]?.arrayValue?.compactMap { $0["name"] } == ["Ticket.TXT"])
  let browser = try FileBrowser(Args(args), f.config)
  #expect(browser.indexedEntry(match.path) != nil)
  for hit in [excluded.path, sibling.path, f.root.path + "/sub/missing", "/not-granted"] {
    #expect(browser.indexedEntry(hit) == nil)
  }
}

@Test func filesGrepLiteralContextPaginationAndBinarySkipping() async throws {
  let f = try Fixture()
  try f.write("test.txt", "before\r\na.b\naXb\na.b")
  try f.write("binary.txt", "a.b\u{0}")
  try f.write("test.log", "a.b")
  try f.write("other.md", "a.b")
  var args: [String: JSON] = ["query": "a.b", "extensions": ["txt"], "context": 1, "limit": 1]
  let first = try await call(f.config, "grep", args)
  let hit = try #require(first["items"]?.arrayValue?.first)
  #expect(hit["line"] == 2 && hit["before"] == ["before"] && hit["after"] == ["aXb"])
  args["cursor"] = .string(try #require(first["next_cursor"]?.stringValue))
  let second = try await call(f.config, "grep", args)
  #expect(second["items"]?.arrayValue?.first?["line"] == 4)
  #expect(second["next_cursor"] == nil)
}

@Test func filesHiddenOptInKeepsSensitiveNamesProtected() async throws {
  let f = try Fixture()
  try f.write(".example", "visible")
  try f.write(".env.local", "private")
  try f.write(".git/config", "private")
  try f.write("ignored/a.md", "private")
  f.config = try Config.parse(
    """
    tools = ["files_read"]
    [filesystem]
    enabled = true
    read_roots = ["\(f.root.path)/ignored", "\(f.root.path)"]
    show_hidden = true
    exclude = ["ignored"]
    """)
  let tree = try await call(f.config, "tree", ["path": f.path()])
  #expect(tree["items"]?.arrayValue?.compactMap { $0["name"] } == [".example"])
  let blocked = try await call(f.config, "read", ["path": f.path("ignored/a.md")])
  #expect(blocked["error"]?["code"] == "PERMISSION_DENIED")
}

@Test func filesGrepBoundsLongLinesAndKeepsTheMatch() async throws {
  let f = try Fixture()
  let long = String(repeating: "z", count: FileText.pageBytes + 5)
  let valid = String(repeating: "🚀", count: 600) + "found"
  try f.write("a", long + "found\n" + valid + "\n")
  let result = try await call(f.config, "grep", ["query": "found"])
  let items = try #require(result["items"]?.arrayValue)
  #expect(items.count == 1)
  let hit = try #require(items.first)
  #expect(hit["line"] == 2 && hit["truncated"] == true)
  #expect(hit["text"]?.stringValue?.contains("found") == true)
  #expect(result["warnings"] != nil)
}

@Test func filesRespectCancellationAndInvalidCursors() async throws {
  let f = try Fixture()
  try f.write("a", "text")
  let config = f.config
  for action in ["search", "grep"] {
    let task = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try await call(config, action, ["query": "text"])
    }
    let result = try await task.value
    #expect(result["error"]?["code"] == "TIMEOUT")
  }
  let invalid = try await call(config, "read", ["path": f.path("a"), "cursor": "malformed"])
  #expect(invalid["error"]?["code"] == "INVALID_ARGUMENT")
  let exclusive = try await call(config, "read", ["path": f.path("a"), "offset": 1, "cursor": "a:0:1"])
  #expect(exclusive["error"]?["code"] == "INVALID_ARGUMENT")
}

@Test func filesTreeCapsResultsAcrossPages() async throws {
  let f = try Fixture()
  for i in 0...500 { try f.write("entry-\(i)", "") }
  var args: [String: JSON] = ["path": f.path(), "limit": 500]
  var names = Set<String>()
  repeat {
    let result = try await call(f.config, "tree", args)
    #expect(result["warnings"] != nil)
    let page = try #require(result["items"]?.arrayValue)
    try #require(!page.isEmpty)
    for item in page {
      let name = try #require(item["name"]?.stringValue)
      try #require(names.insert(name).inserted)
    }
    args["cursor"] = result["next_cursor"]
  } while args["cursor"] != nil
  #expect(names.count == 500)
}

@Test func filesReleaseCheckedDescriptors() throws {
  let f = try Fixture()
  try f.write("entry-0", "data")
  let dir = try FileAccess(f.config).openPath(f.root.path)
  let fd: Int32 = try {
    let file = try FileAccess(f.config).openPath(f.root.path + "/entry-0")
    return file.fd
  }()
  // Descriptor numbers can be reused by parallel tests, so only check for the original inode.
  var old = stat()
  var current = stat()
  #expect(fstatat(dir.fd, "entry-0", &old, AT_SYMLINK_NOFOLLOW) == 0)
  #expect(fstat(fd, &current) != 0 || current.st_ino != old.st_ino)
}
