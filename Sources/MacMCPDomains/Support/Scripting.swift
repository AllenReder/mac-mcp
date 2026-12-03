import AppKit
import Foundation
import MacMCPCore
import OSAKit

/// Runs AppleScript and JXA (JavaScript for Automation) in-process on the main thread.
///
/// Prefer `jxaJSON` for structured data by ending the script with `JSON.stringify(...)`.
/// Always embed strings using `Scripting.quote` (AppleScript) or `Scripting.jsLiteral` (JXA) instead of manual concatenation.
public enum Scripting {
  /// Execute AppleScript and return the result descriptor.
  public static func applescript(_ source: String) async throws -> NSAppleEventDescriptor {
    try await MainActor.run {
      guard let script = NSAppleScript(source: source) else { throw ToolError.app("Failed to compile AppleScript") }
      var err: NSDictionary?
      let result = script.executeAndReturnError(&err)
      if let err { throw mapError(err) }
      return result
    }
  }

  /// Execute JXA and return the result as a string.
  public static func jxa(_ source: String) async throws -> String? {
    try await MainActor.run {
      guard let lang = OSALanguage(forName: "JavaScript") else { throw ToolError.app("JavaScript OSA language not found") }
      let script = OSAScript(source: source, language: lang)
      var err: NSDictionary?
      guard let result = script.executeAndReturnError(&err) else {
        throw mapError(err ?? [:])
      }
      if let err { throw mapError(err) }
      return result.stringValue
    }
  }

  /// Execute a JXA script returning `JSON.stringify(...)` and parse the result.
  public static func jxaJSON(_ source: String) async throws -> JSON {
    guard let s = try await jxa(source) else { return .null }
    do { return try JSON.parse(s) } catch { throw ToolError.app("Script did not return valid JSON: \(s.prefix(200))") }
  }

  /// Format an AppleScript string literal (including surrounding quotes).
  public static func quote(_ s: String) -> String {
    "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
  }

  /// Format any JSON value as a JavaScript literal.
  public static func jsLiteral(_ value: JSON) -> String { value.encoded() }

  public static func jsLiteral(_ s: String) -> String { JSON.string(s).encoded() }

  static func mapError(_ err: NSDictionary) -> ToolError {
    let num = (err[NSAppleScript.errorNumber] as? Int) ?? (err["OSAScriptErrorNumberKey"] as? Int) ?? 0
    let msg =
      (err[NSAppleScript.errorMessage] as? String) ?? (err["OSAScriptErrorMessageKey"] as? String)
      ?? (err[NSAppleScript.errorBriefMessage] as? String) ?? "Script error"
    switch num {
    case -1743:
      return ToolError(.permissionDenied, "Missing Automation permission to control this app: \(msg)", fix: "Allow mac-mcp in System Settings > Privacy & Security > Automation")
    case -1744:
      return ToolError(.permissionNotDetermined, "Automation authorization required: \(msg)", fix: "Call access_request to request automation permission")
    case -1728, -1719:
      return ToolError(.notFound, msg)
    case -10000 where msg.contains("exist"):
      return ToolError(.notFound, msg)
    case -600:
      return ToolError(.appError, "Target app is not running: \(msg)")
    case -1712:
      return ToolError(.timeout, "Apple Event timed out: \(msg)")
    default:
      return ToolError(.appError, msg, details: .number(Double(num)))
    }
  }
}
