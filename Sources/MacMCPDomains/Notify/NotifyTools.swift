import AVFoundation
import AppKit
import Foundation
import MacMCPCore
import NaturalLanguage
import UserNotifications

/// notify: notifications, prompt dialogs, and speech.
enum NotifyTools {
  static var all: [ToolSpec] { [notify] }

  // MARK: - post

  /// Handles notification clicks (opening `open_url`) and enables foreground presentation. Installed on first post.
  final class Delegate: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    static let shared = Delegate()

    func userNotificationCenter(
      _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
      withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
      completionHandler([.banner, .list, .sound])
    }

    func userNotificationCenter(
      _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
      withCompletionHandler completionHandler: @escaping () -> Void
    ) {
      if response.actionIdentifier == UNNotificationDefaultActionIdentifier,
        let s = response.notification.request.content.userInfo["open_url"] as? String, let url = URL(string: s)
      {
        DispatchQueue.main.async { NSWorkspace.shared.open(url) }
      }
      completionHandler()
    }
  }

  static func sound(_ name: String?) throws -> UNNotificationSound? {
    switch name ?? "default" {
    case "default": return .default
    case "none": return nil
    case let n:
      let available = systemSounds()
      guard available.contains(n) else {
        throw ToolError.invalid("Unknown sound: \(n)", details: ["available": .array((["default", "none"] + available).map { .string($0) })])
      }
      return UNNotificationSound(named: UNNotificationSoundName(n))
    }
  }

  static func systemSounds() -> [String] {
    let dirs = ["/System/Library/Sounds", NSHomeDirectory() + "/Library/Sounds"]
    return dirs.flatMap { (try? FileManager.default.contentsOfDirectory(atPath: $0)) ?? [] }
      .map { ($0 as NSString).deletingPathExtension }.sorted()
  }

  static func post(_ args: Args, _ ctx: ToolContext) async throws -> ToolResult {
    guard Bundle.main.bundleIdentifier != nil else {
      throw ToolError.unsupported(
        "Sending notifications requires running from inside mac-mcp.app (current process has no bundle ID)",
        details: ["use": "the installed mac-mcp.app background agent"])
    }
    let content = UNMutableNotificationContent()
    content.title = try args.requiredString("title")
    if let s = try args.string("subtitle") { content.subtitle = s }
    if let b = try args.string("body") { content.body = b }
    content.sound = try sound(try args.string("sound"))
    if let u = try args.string("open_url") {
      guard let url = URL(string: u), url.scheme != nil else { throw ToolError.invalid("Invalid open_url: \(u)") }
      content.userInfo = ["open_url": url.absoluteString]
    }
    let center = UNUserNotificationCenter.current()
    if center.delegate == nil { center.delegate = Delegate.shared }
    let id = UUID().uuidString
    do { try await center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil)) } catch {
      throw ToolError.app("Failed to send notification", underlying: error)
    }
    try? await Task.sleep(for: .milliseconds(300))
    let delivered = await center.deliveredNotifications().contains { $0.request.identifier == id }
    let settings = await center.notificationSettings()
    var warnings: [String] = []
    if settings.alertSetting != .enabled { warnings.append("Notification alert style is set to None; it will only appear in Notification Center") }
    return .receipt(
      JSON.obj(["id": id, "outcome": delivered ? "delivered" : "submitted", "title": content.title]),
      summary: delivered ? "Sent notification \"\(content.title)\"" : "Submitted notification \"\(content.title)\" (delivery unconfirmed)")
      .withWarnings(warnings)
  }

  // MARK: - ask

  struct AskResult: Equatable {
    var button: String?
    var choice: String?
    var text: String?
    var cancelled: Bool
    var timedOut: Bool

    var json: JSON {
      JSON.obj(["button": button, "choice": choice, "text": text, "cancelled": cancelled, "timed_out": timedOut])
    }
  }

  static let cancelTitles: Set<String> = ["Cancel", "取消"]

  /// Validates button titles: defaults to ["OK"] and ensures a Cancel button is present.
  static func askButtons(_ given: [String]?) throws -> [String] {
    var b = given ?? ["OK"]
    if b.isEmpty { b = ["OK"] }
    if b.count > 4 { throw ToolError.invalid("buttons accepts at most 4 items") }
    if b.contains(where: { $0.trimmingCharacters(in: .whitespaces).isEmpty }) { throw ToolError.invalid("Button titles must not be empty") }
    if Set(b).count != b.count { throw ToolError.invalid("Button titles must be unique") }
    if !b.contains(where: cancelTitles.contains) { b.append("Cancel") }
    return b
  }

  @MainActor
  static func runAsk(
    title: String, message: String, buttons: [String], choices: [String]?, textInput: String?, timeout: TimeInterval
  ) -> AskResult {
    NSApp.activate(ignoringOtherApps: true)
    let a = NSAlert()
    a.messageText = title
    a.informativeText = message
    for b in buttons {
      let btn = a.addButton(withTitle: b)
      if cancelTitles.contains(b) { btn.keyEquivalent = "\u{1b}" }
    }
    var popup: NSPopUpButton?
    var field: NSTextField?
    var views: [NSView] = []
    if let choices, !choices.isEmpty {
      let p = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 320, height: 26), pullsDown: false)
      p.addItems(withTitles: choices)
      popup = p
      views.append(p)
    }
    if let textInput {
      let f = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
      f.stringValue = textInput
      field = f
      views.append(f)
    }
    if views.count == 1 {
      a.accessoryView = views[0]
    } else if views.count > 1 {
      let stack = NSStackView(views: views)
      stack.orientation = .vertical
      stack.alignment = .leading
      stack.spacing = 8
      stack.frame = NSRect(x: 0, y: 0, width: 320, height: 26 + 24 + 8)
      a.accessoryView = stack
    }
    a.window.level = .floating
    if let field { a.window.initialFirstResponder = field }
    var timedOut = false
    DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
      if a.window.isVisible {
        timedOut = true
        NSApp.abortModal()
      }
    }
    let r = a.runModal()
    if timedOut { return AskResult(cancelled: false, timedOut: true) }
    let idx = r.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
    let button = buttons.indices.contains(idx) ? buttons[idx] : nil
    let cancelled = button.map(cancelTitles.contains) ?? true
    if cancelled { return AskResult(button: button, cancelled: true, timedOut: false) }
    return AskResult(
      button: button, choice: popup?.titleOfSelectedItem, text: field?.stringValue, cancelled: false, timedOut: false)
  }

  static func ask(_ args: Args, _ ctx: ToolContext) async throws -> ToolResult {
    guard UI.isAvailable else { throw ToolError.unsupported("No graphical session is available to show a dialog") }
    let message = try args.requiredString("message")
    let title = try args.string("title") ?? "mac-mcp Prompt"
    let buttons = try askButtons(try args.stringArray("buttons"))
    let choices = try args.stringArray("choices")
    if let choices {
      if choices.isEmpty || choices.count > 50 { throw ToolError.invalid("choices must have between 1 and 50 items") }
    }
    var textInput: String?
    if let v = args["text_input"], !v.isNull {
      if let b = v.boolValue { textInput = b ? "" : nil } else if let s = v.stringValue { textInput = s } else {
        throw ToolError.invalid("text_input must be a boolean or default text string")
      }
    }
    let timeout = try args.double("timeout_s") ?? 300
    guard timeout > 0 && timeout <= 3600 else { throw ToolError.invalid("timeout_s must be between 0 and 3600") }
    let input = textInput
    let r = await MainActor.run {
      runAsk(title: title, message: message, buttons: buttons, choices: choices, textInput: input, timeout: timeout)
    }
    let summary = r.timedOut ? "Timed out waiting for response" : r.cancelled ? "User cancelled" : "User selected \"\(r.button ?? "")\""
    return .item(r.json, summary: summary)
  }

  // MARK: - speak

  /// Speaks an utterance to completion, retaining the synthesizer and delegate for the duration.
  @MainActor
  final class Speaker: NSObject, AVSpeechSynthesizerDelegate {
    private let synth = AVSpeechSynthesizer()
    private var continuation: CheckedContinuation<Bool, Never>?
    private static var active: Set<Speaker> = []

    static func speak(_ u: AVSpeechUtterance) async -> Bool {
      let s = Speaker()
      active.insert(s)
      defer { active.remove(s) }
      return await withTaskCancellationHandler {
        await withCheckedContinuation { c in
          s.continuation = c
          s.synth.delegate = s
          s.synth.speak(u)
        }
      } onCancel: {
        Task { @MainActor in s.synth.stopSpeaking(at: .immediate) }
      }
    }

    private func finish(_ ok: Bool) {
      continuation?.resume(returning: ok)
      continuation = nil
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
      Task { @MainActor in self.finish(true) }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
      Task { @MainActor in self.finish(false) }
    }
  }

  /// Resolves a voice by identifier, display name, or language code (or auto-detects from text when nil).
  static func voice(_ spec: String?, text: String) throws -> AVSpeechSynthesisVoice? {
    let voices = AVSpeechSynthesisVoice.speechVoices()
    guard let spec else {
      let r = NLLanguageRecognizer()
      r.processString(text)
      guard let lang = r.dominantLanguage?.rawValue else { return nil }
      let pref = Locale.preferredLanguages.first { $0.hasPrefix(lang) }
      return AVSpeechSynthesisVoice(language: pref ?? lang)
        ?? voices.first { $0.language.hasPrefix(lang.split(separator: "-").first.map(String.init) ?? lang) }
    }
    if let v = AVSpeechSynthesisVoice(identifier: spec) { return v }
    if let v = voices.first(where: { $0.name.caseInsensitiveCompare(spec) == .orderedSame }) { return v }
    if let v = voices.first(where: { $0.language.caseInsensitiveCompare(spec.replacingOccurrences(of: "_", with: "-")) == .orderedSame }) {
      return AVSpeechSynthesisVoice(language: v.language) ?? v
    }
    let list = voices.map { "\($0.name) (\($0.language))" }.sorted()
    throw ToolError.invalid("Voice not found: \(spec)", details: ["available": .array(list.prefix(80).map { .string($0) })])
  }

  /// Converts a speed multiplier relative to the default rate into `AVSpeechUtterance.rate`.
  static func utteranceRate(_ multiplier: Double) -> Float {
    let r = Float(multiplier) * AVSpeechUtteranceDefaultSpeechRate
    return min(max(r, AVSpeechUtteranceMinimumSpeechRate), AVSpeechUtteranceMaximumSpeechRate)
  }

  static func speak(_ args: Args, _ ctx: ToolContext) async throws -> ToolResult {
    let text = try args.requiredString("text")
    if text.count > 20_000 { throw ToolError.invalid("text must be at most 20,000 characters") }
    let rate = try args.double("rate") ?? 1
    guard rate >= 0.5 && rate <= 2 else { throw ToolError.invalid("rate must be between 0.5 and 2") }
    let u = AVSpeechUtterance(string: text)
    let v = try voice(try args.string("voice"), text: text)
    u.voice = v
    u.rate = utteranceRate(rate)
    let start = Date()
    let finished = await Speaker.speak(u)
    if Task.isCancelled { throw ToolError(.timeout, "Speech cancelled") }
    let secs = (Date().timeIntervalSince(start) * 10).rounded() / 10
    return .receipt(
      JSON.obj([
        "outcome": finished ? "spoken" : "stopped", "voice": v?.name, "language": v?.language, "characters": text.count,
        "duration_s": secs,
      ]), summary: finished ? "Finished speaking (\(secs)s)" : "Speech interrupted")
  }

  // MARK: - Tool Spec

  static let notify = ToolSpec(
    name: "notify", title: "Notifications & Prompts",
    description: "macOS notifications, prompt dialogs, and speech.",
    group: "notify", annotation: .A,
    params: [
      Param("title", .string),
      Param("body", .string),
      Param("subtitle", .string),
      Param("sound", .string, "default, none, or sound name (e.g. Glass)"),
      Param("open_url", .string, "URL on click"),
      Param("message", .string),
      Param("buttons", .array(.string), "Default [\"OK\"]; Cancel appended if omitted", maxItems: 4),
      Param("choices", .array(.string), "Dropdown choices", minItems: 1, maxItems: 50),
      Param(
        "text_input",
        .custom(schema: ["anyOf": [["type": "boolean"], ["type": "string"]]], check: .boolOrString),
        "true or default text (non-password)"),
      Param("timeout_s", .number, "Default 300s", exclusiveMinimum: 0, maximum: 3600),
      Param("text", .string, maxLength: 20_000),
      Param("voice", .string, "Name, ID, or language (default auto)"),
      Param("rate", .number, "Default 1", minimum: 0.5, maximum: 2),
    ],
    actions: [
      ActionSpec(
        "post", "Notification", required: ["title"], optional: ["body", "subtitle", "sound", "open_url"], effect: .create,
        permissions: [.notifications], example: #"{"action":"post","title":"Build finished","body":"Completed in 3 minutes"}"#
      ) { try await post($0, $1) },
      ActionSpec(
        "ask", "Dialog -> {button?,choice?,text?,cancelled,timed_out}",
        required: ["message"], optional: ["title", "buttons", "choices", "text_input", "timeout_s"], effect: .create,
        example: #"{"action":"ask","message":"Overwrite existing file?","buttons":["Overwrite","Save As"]}"#
      ) { try await ask($0, $1) },
      ActionSpec(
        "speak", "Speak text", required: ["text"], optional: ["voice", "rate"], effect: .create
      ) { try await speak($0, $1) },
    ])
}

extension NotifyTools {
  /// Installs the notification delegate at startup so clicking a notification opens `open_url` even if it launches the process.
  static func installDelegate() {
    guard Bundle.main.bundleIdentifier != nil else { return }
    let center = UNUserNotificationCenter.current()
    if center.delegate == nil { center.delegate = Delegate.shared }
  }
}
