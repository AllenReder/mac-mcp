import Foundation

/// Outcome of a user confirmation request.
public enum ConfirmOutcome: Sendable {
  case accepted
  case declined
  /// Confirmation cannot be requested (client does not support elicitation and no local dialog is available).
  case unavailable
}

/// Mechanism for requesting user confirmation via elicitation or a local dialog.
public protocol Confirmer: Sendable {
  func confirm(title: String, message: String) async -> ConfirmOutcome
}

/// Permission probe, implemented in MacMCPDomains (which depends on system frameworks).
public protocol PermissionChecking: Sendable {
  /// Returns granted / write_only / denied / not_determined / restricted / n/a.
  func status(of permission: Permission) async -> String
}

/// Execution context for a single tool invocation.
public final class ToolContext: @unchecked Sendable {
  public let config: Config
  public let toolName: String
  public let actionName: String
  public let confirmer: Confirmer?
  public let permissions: PermissionChecking?
  private let progressSink: (@Sendable (Double, Double?, String?) -> Void)?

  public init(
    config: Config, toolName: String, actionName: String, confirmer: Confirmer?,
    permissions: PermissionChecking?, progress: (@Sendable (Double, Double?, String?) -> Void)?
  ) {
    self.config = config
    self.toolName = toolName
    self.actionName = actionName
    self.confirmer = confirmer
    self.permissions = permissions
    self.progressSink = progress
  }

  /// Emits a progress notification if the client supplied a progressToken in the request.
  public func progress(_ value: Double, total: Double? = nil, message: String? = nil) {
    progressSink?(value, total, message)
  }

  /// Requests user confirmation, throwing if declined or unavailable. Call from handlers needing dynamic confirmation.
  public func requireConfirmation(_ message: String) async throws {
    guard let confirmer else {
      throw ToolError(.confirmationRequired, "This action requires user confirmation, but confirmation is currently unavailable: \(message)")
    }
    switch await confirmer.confirm(title: "mac-mcp: \(toolName)" + (actionName.isEmpty ? "" : ".\(actionName)"), message: message) {
    case .accepted: return
    case .declined: throw ToolError(.permissionDenied, "User declined this action")
    case .unavailable:
      throw ToolError(.confirmationRequired, "This action requires user confirmation, but confirmation is currently unavailable: \(message)")
    }
  }

  /// Checks a required permission and throws the corresponding error if not granted.
  public func require(_ permission: Permission) async throws {
    guard let permissions else { return }
    let s = await permissions.status(of: permission)
    switch s {
    case "granted", "n/a": return
    case "app_not_running": return  // Automation permission cannot be determined upfront; let script errors decide
    case "not_determined":
      let call: String
      if case .automation(let bundle) = permission {
        call = "access_request(domain: \"automation\", target_app: \"\(bundle)\")"
      } else {
        call = "access_request(domain: \"\(permission)\")"
      }
      throw ToolError(.permissionNotDetermined, "\(permission) permission has not been granted yet", fix: "Call \(call)")
    case "write_only":
      throw ToolError(
        .permissionDenied, "\(permission) only has write-only access; full access is required",
        fix: "Change to Full Access in System Settings > Privacy & Security")
    default:
      throw ToolError(
        .permissionDenied, "\(permission) permission was denied (\(s))",
        fix: "Enable \(permission) for mac-mcp in System Settings > Privacy & Security")
    }
  }

  /// Runs idempotently: when request_id is present, retries within 24 hours return the first result.
  public func idempotent(_ args: Args, _ body: () async throws -> ToolResult) async throws -> ToolResult {
    guard let rid = try args.string("request_id") else { return try await body() }
    let key = IdempotencyCache.key(tool: toolName, action: actionName, requestID: rid)
    if let cached = await IdempotencyCache.shared.lookup(key) { return cached }
    let result = try await body()
    await IdempotencyCache.shared.store(key, result)
    return result
  }
}
