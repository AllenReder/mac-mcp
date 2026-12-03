import Foundation
import Testing

@testable import MacMCPCore

@Test func parsesDates() throws {
  let d = try #require(DateCodec.parse("2026-12-01"))
  #expect(d.isDateOnly)
  let t = try #require(DateCodec.parse("2026-12-01T09:30+08:00"))
  #expect(!t.isDateOnly)
  #expect(DateCodec.format(t.date, timeZone: TimeZone(secondsFromGMT: 8 * 3600)!) == "2026-12-01T09:30:00+08:00")
  #expect(DateCodec.parse("2026-02-30") == nil)
  #expect(DateCodec.parse("2026-12-01T25:00") == nil)
}

@Test func parsesConfig() throws {
  let c = try Config.parse(
    """
    tools = [
      "default", # base tools
      "comms",   # mail & messages
    ]
    experimental = true
    [policy]
    "reminders_delete.list" = "deny"
    mail_send = "confirm"
    notes_write.replace = "confirm"
    [files]
    roots = [
      "~",
      "/Volumes/My \\"Data\\"", # escaped quote
    ]
    """)
  #expect(c.tools == ["default", "comms"])
  #expect(c.experimental)
  #expect(c.policy["reminders_delete.list"] == "deny")
  #expect(c.policy["mail_send"] == "confirm")
  #expect(c.policy["notes_write.replace"] == "confirm")
  #expect(c.fileRoots == ["~", "/Volumes/My \"Data\""])
}

@Test func rejectsInvalidConfig() throws {
  let badConfigs = [
    // Unknown top-level key / section
    "tool = [\"all\"]",
    "[unknown]\nfoo = 1",
    // Wrong value types
    "tools = \"all\"",
    "tools = [123]",
    "tools = [\"\"]",
    "experimental = \"true\"",
    "policy = \"allow\"",
    "files = \"~\"",
    "[files]\nroot = [\"~\"]",
    "[files]\nroots = \"~\"",
    "[files]\nroots = [\"\"]",
    // Invalid policy values & duplicates
    "[policy]\nx = \"maybe\"",
    "[policy]\n\"a.b\" = \"deny\"\na.b = \"allow\"",
    "[policy]\na.b.c = \"deny\"",
    // Malformed TOML arrays & strings
    "tools = [\n  \"default\"",
    "tools = [\"a\", , \"b\"]",
    "tools = [,]",
    "tools = [\"unterminated]",
  ]
  for raw in badConfigs {
    #expect(throws: ToolError.self, "Expected Config.parse to reject: \(raw)") {
      _ = try Config.parse(raw)
    }
  }
}

@Test func configProviderExposesErrorsAndKeepsValidConfig() throws {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mac-mcp-cfg-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: dir) }
  let path = dir.appendingPathComponent("config.toml").path

  try "tools = [\"default\"]\nexperimental = true\n".write(toFile: path, atomically: true, encoding: .utf8)
  final class LogBox: @unchecked Sendable { var messages: [String] = [] }
  let logs = LogBox()
  let provider = ConfigProvider(path: path, log: { logs.messages.append($0) })
  #expect(provider.lastError == nil)
  #expect(provider.current.experimental == true)

  // Write invalid config with a strictly newer mtime
  try "tools = \"all\"\n".write(toFile: path, atomically: true, encoding: .utf8)
  let future = Date().addingTimeInterval(5)
  try FileManager.default.setAttributes([.modificationDate: future], ofItemAtPath: path)

  #expect(provider.reloadIfChanged() == false)
  #expect(provider.current.experimental == true)
  #expect(provider.lastError?.contains("tools must be an array") == true)
  #expect(logs.messages.count == 1)
}

@Test func parsesRecurrenceAndAlarm() throws {
  let r = try RecurrenceSpec.parse(["freq": "weekly", "by_weekday": ["MO", "FR"], "count": 3])
  #expect(r.freq == .weekly && r.byWeekday == ["MO", "FR"] && r.count == 3)
  #expect(throws: ToolError.self) { try RecurrenceSpec.parse(["freq": "weekly", "until": "2026-12-31", "count": 2]) }
  #expect(try AlarmSpec.parse(["before_minutes": 15]) == .relative(minutesBefore: 15))
  #expect(throws: ToolError.self) { try AlarmSpec.parse(["before_minutes": 15, "at": "2026-12-01"]) }
  #expect(throws: ToolError.self) { try AlarmSpec.parse(["before_minutes": 15, "on": "arrive"]) }
  #expect(throws: ToolError.self) { try AlarmSpec.parse(["before_minutes": 15, "extra": 1]) }
  #expect(throws: ToolError.self) { try PlaceSpec.parse(["query": "Apple Park", "extra": 1], field: "near") }
  #expect(throws: ToolError.self) { try PlaceSpec.parse(["lat": 37.3, "lon": -122.0, "extra": 1], field: "near") }
  #expect(throws: ToolError.self) { try Args(["r": ["start": "2026-12-01", "extra": "x"]]).range("r") }
}

func sampleRegistry() -> ToolRegistry {
  let tool = ToolSpec(
    name: "demo_write", title: "demo", description: "demo", group: "core", annotation: .W,
    params: [Param("id", .string, "id"), Param("ids", .array(.string), "ids"), Param("title", .string, "t"),
             Param("a", .string, "a"), Param("b", .string, "b")],
    actions: [
      ActionSpec("update", "u", required: ["id"], optional: ["title"], effect: .modify) { _, _ in ToolResult([:]) },
      ActionSpec("pick", "p", required: ["a|b"], exclusive: [["a", "b"]], effect: .modify) { _, _ in ToolResult([:]) },
      ActionSpec("remove", "r", effect: .remove) { _, _ in ToolResult([:]) },
    ])
  return ToolRegistry(tools: [tool])
}

@Test func validatesArguments() throws {
  let reg = sampleRegistry()
  let tool = try #require(reg.tool(named: "demo_write"))
  var cfg = Config()
  cfg.tools = ["all"]
  #expect(throws: ToolError.self) { try reg.validate(tool, ["action": "update", "id": "x", "ids": ["y"]], config: cfg) }
  #expect(throws: ToolError.self) { try reg.validate(tool, ["action": "update"], config: cfg) }
  #expect(throws: ToolError.self) { try reg.validate(tool, ["action": "pick", "a": "1", "b": "2"], config: cfg) }
  #expect(throws: ToolError.self) { try reg.validate(tool, ["action": "update", "id": 3], config: cfg) }
  _ = try reg.validate(tool, ["action": "pick", "b": "2"], config: cfg)
  // Actions with policy "deny" are omitted from the action enum
  cfg.policy["demo_write.remove"] = "deny"
  #expect(reg.visibleActions(tool, config: cfg).map(\.name) == ["update", "pick"])
  cfg.policy["demo_write.remove"] = "confirm"
  #expect(reg.visibleActions(tool, config: cfg).map(\.name) == ["update", "pick", "remove"])
}

@Test func rejectsNegativeCursor() {
  #expect(Pagination.decode(Data("o:-1".utf8).base64EncodedString()) == nil)
  #expect(Pagination.decode(Pagination.encode(5)) == 5)
  #expect(Pagination.slice([1, 2, 3], limit: 2, offset: -1).page.isEmpty)
}

@Test func singleToolRespectsAvailability() throws {
  let tool = ToolSpec(
    name: "demo_single", title: "d", description: "d", group: "core", annotation: .R, params: [],
    actions: [ActionSpec("", "s", effect: .read, availability: { .unverified("test") }) { _, _ in ToolResult([:]) }])
  let reg = ToolRegistry(tools: [tool])
  var cfg = Config()
  cfg.tools = ["all"]
  #expect(throws: ToolError.self) { try reg.validate(tool, [:], config: cfg) }
  cfg.experimental = true
  _ = try reg.validate(tool, [:], config: cfg)
}

final class Counter: @unchecked Sendable {
  private let lock = NSLock()
  private var n = 0
  func bump() -> Int { lock.withLock { n += 1; return n } }
  var value: Int { lock.withLock { n } }
}

struct CountingConfirmer: Confirmer {
  let counter: Counter
  func confirm(title: String, message: String) async -> ConfirmOutcome {
    _ = counter.bump()
    return .accepted
  }
}

@Test func idempotentRetrySkipsConfirmation() async throws {
  let runs = Counter()
  let confirms = Counter()
  let tool = ToolSpec(
    name: "demo_send", title: "d", description: "d", group: "core", annotation: .W, params: [.requestID],
    actions: [
      ActionSpec("", "send", optional: ["request_id"], effect: .send) { args, ctx in
        try await ctx.idempotent(args) { ToolResult(["run": .number(Double(runs.bump()))]) }
      }
    ])
  let reg = ToolRegistry(tools: [tool])
  var cfg = Config()
  cfg.tools = ["all"]
  let rid = "test-\(UUID().uuidString)"
  for _ in 0..<2 {
    let r = await reg.call(name: "demo_send", arguments: ["request_id": .string(rid)], config: cfg) { t, a in
      ToolContext(
        config: cfg, toolName: t.name, actionName: a.name, confirmer: CountingConfirmer(counter: confirms),
        permissions: nil, progress: nil)
    }
    #expect(r?.isError == false)
    #expect(r?.structured["run"]?.intValue == 1)
  }
  #expect(runs.value == 1)
  #expect(confirms.value == 1)
}
