import AppKit
import Foundation
import MacMCPCore

/// Process UI environment. main.swift sets `appRunning` when starting NSApplication.
public enum UI {
  nonisolated(unsafe) public static var appRunning = false

  /// Whether UI alerts can be presented (NSApplication is running in a GUI session).
  public static var isAvailable: Bool { appRunning }

  /// Present a modal alert and return the clicked button index (0-based), or nil on timeout.
  @MainActor
  public static func alert(
    title: String, message: String, buttons: [String], style: NSAlert.Style = .informational,
    textInput: String? = nil, timeout: TimeInterval? = nil
  ) -> (button: Int, text: String?)? {
    NSApp.activate(ignoringOtherApps: true)
    let a = NSAlert()
    a.messageText = title
    a.informativeText = message
    a.alertStyle = style
    for b in buttons { a.addButton(withTitle: b) }
    var field: NSTextField?
    if let textInput {
      let f = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
      f.stringValue = textInput
      a.accessoryView = f
      field = f
    }
    a.window.level = .floating
    var timedOut = false
    if let timeout {
      DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
        if a.window.isVisible {
          timedOut = true
          NSApp.abortModal()
        }
      }
    }
    let r = a.runModal()
    if timedOut { return nil }
    let idx = r.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
    return (idx, field?.stringValue)
  }
}

/// Local confirmation dialog used when MCP elicitation is unavailable.
public struct LocalConfirmer: Confirmer {
  public init() {}

  public func confirm(title: String, message: String) async -> ConfirmOutcome {
    guard UI.isAvailable else { return .unavailable }
    let r = await MainActor.run {
      UI.alert(title: title, message: message, buttons: ["Run", "Cancel"], style: .warning, timeout: 120)
    }
    guard let r else { return .declined }
    return r.button == 0 ? .accepted : .declined
  }
}
