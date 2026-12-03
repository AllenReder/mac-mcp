import Foundation
import Testing

@testable import MacMCPCore
@testable import MacMCPDomains

// MARK: - Registration

/// Trimmed tool inventory: keeps only personal-data tools and notify, without Shortcuts-backed tools.
@Test func trimmedToolList() throws {
  let registry = ToolRegistry(tools: AllTools.make())
  #expect(registry.tools.map(\.name) == [
    "access_read", "access_request",
    "reminders_read", "reminders_write", "reminders_delete",
    "calendar_read", "calendar_write", "calendar_delete",
    "contacts_read", "contacts_write", "contacts_delete",
    "notes_read", "notes_write", "notes_delete",
    "mail_read", "mail_write", "mail_delete", "mail_send",
    "messages_read", "messages_send",
    "photos_read", "photos_write",
    "notify",
  ])
  var cfg = Config()
  cfg.tools = ["default"]
  #expect(Set(registry.exposedTools(config: cfg).map(\.name)) == Set(ToolRegistry.defaultTools))
}

// MARK: - Notifications

@Test func askButtonsAlwaysHaveCancel() throws {
  #expect(try NotifyTools.askButtons(nil) == ["OK", "Cancel"])
  #expect(try NotifyTools.askButtons(["Yes", "No"]) == ["Yes", "No", "Cancel"])
  #expect(try NotifyTools.askButtons(["OK", "Cancel"]) == ["OK", "Cancel"])
  #expect(throws: ToolError.self) { try NotifyTools.askButtons(["a", "b", "c", "d", "e"]) }
  #expect(throws: ToolError.self) { try NotifyTools.askButtons(["a", "a"]) }
}

@Test func speechRateAndSound() throws {
  #expect(NotifyTools.utteranceRate(1) > 0)
  #expect(NotifyTools.utteranceRate(2) >= NotifyTools.utteranceRate(1))
  #expect(try NotifyTools.sound("none") == nil)
  #expect(throws: ToolError.self) { try NotifyTools.sound("不存在的提示音") }
}
