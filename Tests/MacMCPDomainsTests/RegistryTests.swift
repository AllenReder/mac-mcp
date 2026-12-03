import Foundation
import Testing

@testable import MacMCPCore
@testable import MacMCPDomains

/// All tools register cleanly (complete param definitions, unique names) and generate schemas.
@Test func allToolsRegister() throws {
  let registry = ToolRegistry(tools: AllTools.make())
  var cfg = Config()
  cfg.tools = ["all"]
  cfg.experimental = true
  let list = registry.listJSON(config: cfg)
  #expect((list.arrayValue?.count ?? 0) >= 5)
}

/// specJSON exports per-action rules, while tools_list reflects the active config.
@Test func specExport() throws {
  let registry = ToolRegistry(tools: AllTools.make())
  var cfg = Config()
  cfg.tools = ["calendar_read", "mail_send"]
  cfg.experimental = true
  cfg.policy["calendar_read.free_slots"] = "deny"
  let spec = registry.specJSON(config: cfg, serverVersion: "test", instructions: "instructions")
  let tools = try #require(spec["tools"]?.arrayValue)
  #expect(tools.count == registry.tools.count)
  let send = try #require(tools.first { $0["name"]?.stringValue == "mail_send" })
  #expect(send["single"] == true)
  let sendAction = try #require(send["actions"]?.arrayValue?.first)
  #expect(sendAction["effect"] == "send" && sendAction["confirm"]?["kind"] == "when")
  #expect(sendAction["required"] == ["draft_id"])
  let cal = try #require(tools.first { $0["name"]?.stringValue == "calendar_write" })
  let update = try #require(cal["actions"]?.arrayValue?.first { $0["name"]?.stringValue == "update" })
  #expect(update["required"] == ["id|occurrence_id"])
  #expect(update["exclusive"] == [["id", "occurrence_id"]])
  // tools_list contains only configured tools and omits denied actions
  let list = try #require(spec["tools_list"]?.arrayValue)
  #expect(list.map { $0["name"]?.stringValue } == ["calendar_read", "mail_send"])
  let actions = list[0]["inputSchema"]?["properties"]?["action"]?["enum"]?.arrayValue?.compactMap(\.stringValue)
  #expect(actions == ["calendars", "events", "get"])
  #expect(spec["error_codes"]?.arrayValue?.contains("STALE_ID") == true)
}
