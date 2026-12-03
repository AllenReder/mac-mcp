import AppKit
import Foundation
import MacMCPCore

/// Shared JXA invocation envelope used by Notes and Music (can be moved to Support/Scripting later).
///
/// - All parameters are embedded as a single JSON object `P` via `Scripting.jsLiteral` instead of string interpolation.
/// - Script bodies run inside `function main() { ... }` and return the result value.
/// - Call `fail(code, message)` in JS to raise mac-mcp error codes (NOT_FOUND, LOCKED, CONFLICT, INVALID_ARGUMENT, etc.).
/// - Uncaught exceptions return their Apple Event error number to Swift and are mapped via `Scripting.mapError` (permissions, not found, timeout).
enum JXAEnvelope {
  /// Builds the complete JXA script source.
  static func source(prelude: String, body: String, params: JSON) -> String {
    """
    const P = \(Scripting.jsLiteral(params));
    function fail(code, message) { const e = new Error(message); e.macmcp = { code: code, message: message }; throw e; }
    function ms(d) { return d ? d.getTime() : null; }
    \(prelude)
    function main() {
    \(body)
    }
    (function () {
      try {
        const r = main();
        return JSON.stringify({ ok: true, result: r === undefined ? null : r });
      } catch (e) {
        if (e && e.macmcp) return JSON.stringify({ ok: false, error: e.macmcp });
        return JSON.stringify({ ok: false, error: { code: 'SCRIPT', message: String((e && e.message) || e), number: (e && e.errorNumber) || 0 } });
      }
    })()
    """
  }

  /// Executes the script and unwraps its envelope result.
  static func run(prelude: String, body: String, params: JSON) async throws -> JSON {
    try decode(try await Scripting.jxaJSON(source(prelude: prelude, body: body, params: params)))
  }

  /// Decodes `{ok: true, result}` or throws from `{ok: false, error}`.
  static func decode(_ out: JSON) throws -> JSON {
    guard case .object(let o) = out, let ok = o["ok"]?.boolValue else {
      throw ToolError.app("Unexpected script output format: \(out.encoded().prefix(200))")
    }
    if ok { return o["result"] ?? .null }
    let err = o["error"]?.objectValue ?? [:]
    let code = err["code"]?.stringValue ?? "SCRIPT"
    let message = err["message"]?.stringValue ?? "Script error"
    if code == "SCRIPT" {
      let num = err["number"]?.intValue ?? 0
      if num == 0 { throw ToolError.app(message) }
      throw Scripting.mapError([NSAppleScript.errorNumber: num, NSAppleScript.errorMessage: message] as NSDictionary)
    }
    let fix: String? =
      switch code {
      case "LOCKED": "Unlock or remove the lock in the Notes app and try again"
      case "CONFLICT": "Read again before making changes"
      default: nil
      }
    throw ToolError(ErrorCode(rawValue: code) ?? .appError, message, fix: fix)
  }
}
