import Foundation

/// Machine-readable error codes.
public enum ErrorCode: String, Sendable, CaseIterable {
  case permissionNotDetermined = "PERMISSION_NOT_DETERMINED"
  case permissionDenied = "PERMISSION_DENIED"
  case notFound = "NOT_FOUND"
  case staleID = "STALE_ID"
  case invalidArgument = "INVALID_ARGUMENT"
  case unsupported = "UNSUPPORTED"
  case disabledByConfig = "DISABLED_BY_CONFIG"
  case confirmationRequired = "CONFIRMATION_REQUIRED"
  case locked = "LOCKED"
  case conflict = "CONFLICT"
  case timeout = "TIMEOUT"
  case appError = "APP_ERROR"
}

/// Tool execution failure, converted into a tool result with `isError: true`.
public struct ToolError: Error, Sendable, CustomStringConvertible {
  public let code: ErrorCode
  public let message: String
  public let fix: String?
  public let details: JSON?

  public init(_ code: ErrorCode, _ message: String, fix: String? = nil, details: JSON? = nil) {
    self.code = code
    self.message = message
    self.fix = fix
    self.details = details
  }

  public var json: JSON {
    JSON.obj(["code": code.rawValue, "message": message, "fix": fix, "details": details])
  }

  public var description: String { "\(code.rawValue): \(message)" }

  // Common constructors
  public static func invalid(_ message: String, details: JSON? = nil) -> ToolError {
    ToolError(.invalidArgument, message, details: details)
  }
  public static func notFound(_ what: String) -> ToolError {
    ToolError(.notFound, "Not found: \(what)")
  }
  public static func unsupported(_ message: String, fix: String? = nil, details: JSON? = nil) -> ToolError {
    ToolError(.unsupported, message, fix: fix, details: details)
  }
  public static func app(_ message: String, underlying: Error? = nil) -> ToolError {
    ToolError(.appError, message, details: underlying.map { .string(String(describing: $0)) })
  }
}

extension Error {
  /// Converts any Error into a ToolError.
  public var asToolError: ToolError {
    if let t = self as? ToolError { return t }
    if self is CancellationError { return ToolError(.timeout, "Cancelled") }
    let ns = self as NSError
    return ToolError(.appError, ns.localizedDescription, details: .string("\(ns.domain) \(ns.code)"))
  }
}
