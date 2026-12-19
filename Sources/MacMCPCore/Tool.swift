import Foundation

/// Side-effect classification of an action, used to determine the default authorization policy.
public enum Effect: String, Sendable {
  case read, create, modify, remove, send
}

/// Shorthand for tool-level MCP annotations.
public enum Annot: String, Sendable {
  /// Reads apps, accounts, devices, or external services.
  case R
  /// Reads local inputs or this server's own catalog.
  case L
  /// Local, idempotent, non-destructive interaction (e.g. permission request).
  case I
  /// Appends, creates, opens, or initiates an interaction.
  case A
  /// Overwrites, deletes, sends, or causes other side effects.
  case W

  public var hints: (readOnly: Bool, destructive: Bool, idempotent: Bool, openWorld: Bool) {
    switch self {
    case .R: return (true, false, true, true)
    case .L: return (true, false, true, false)
    case .I: return (false, false, true, false)
    case .A: return (false, false, false, true)
    case .W: return (false, true, false, true)
    }
  }
}

/// System permissions. Probing and requesting live in MacMCPDomains/Support/Permissions.swift.
public enum Permission: Hashable, Sendable, CustomStringConvertible {
  case reminders, calendar, contacts, photos, location, fullDiskAccess, notifications
  /// Automation permission (Apple Events) for controlling a target app.
  case automation(String)

  public var description: String {
    switch self {
    case .reminders: return "reminders"
    case .calendar: return "calendar"
    case .contacts: return "contacts"
    case .photos: return "photos"
    case .location: return "location"
    case .fullDiskAccess: return "full_disk_access"
    case .notifications: return "notifications"
    case .automation(let bundle): return "automation:\(bundle)"
    }
  }

  public static func parse(_ s: String) -> Permission? {
    if s.hasPrefix("automation:") { return .automation(String(s.dropFirst("automation:".count))) }
    let all: [Permission] = [.reminders, .calendar, .contacts, .photos, .location, .fullDiskAccess, .notifications]
    return all.first { $0.description == s }
  }
}

/// Whether an action is available on this machine.
public enum Availability: Sendable {
  /// Verified working on this machine.
  case verified
  /// Only checked against metadata declarations; unverified. Hidden by default and exposed when `experimental = true`.
  case unverified(String)
  /// Not supported on this machine.
  case unavailable(String)

  public var label: String {
    switch self {
    case .verified: return "verified"
    case .unverified: return "unverified"
    case .unavailable: return "unavailable"
    }
  }
}

/// Action handler function.
public typealias ActionHandler = @Sendable (Args, ToolContext) async throws -> ToolResult

/// Determines whether user confirmation is needed; returns the prompt message, or nil to skip confirmation.
public typealias ConfirmCheck = @Sendable (Args, ToolContext) async throws -> String?

public enum ConfirmRule: Sendable {
  /// The handler must build a preview before requesting approval.
  case inHandler
  case never
  case always(String)
  case when(ConfirmCheck)
}

/// Definition of an action. Single-purpose tools have one action with an empty name.
public struct ActionSpec: Sendable {
  public let name: String
  public let summary: String
  /// Required fields; "a|b" means at least one of a or b must be provided.
  public let required: [String]
  public let optional: [String]
  /// Mutually exclusive field groups; at most one field per group may be provided.
  public let exclusive: [[String]]
  public let effect: Effect
  public let recoverable: Bool
  public let confirm: ConfirmRule
  public let permissions: [Permission]
  public let example: String?
  public let availability: @Sendable () -> Availability
  public let handler: ActionHandler

  public init(
    _ name: String,
    _ summary: String,
    required: [String] = [],
    optional: [String] = [],
    exclusive: [[String]] = [],
    effect: Effect,
    recoverable: Bool = true,
    confirm: ConfirmRule = .never,
    permissions: [Permission] = [],
    example: String? = nil,
    availability: @escaping @Sendable () -> Availability = { .verified },
    handler: @escaping ActionHandler
  ) {
    self.name = name
    self.summary = summary
    self.required = required
    self.optional = optional
    self.exclusive = exclusive
    self.effect = effect
    self.recoverable = recoverable
    self.confirm = confirm
    self.permissions = permissions
    self.example = example
    self.availability = availability
    self.handler = handler
  }

  /// All allowed field names (excluding action).
  public var allowedFields: Set<String> {
    var s = Set(optional)
    for r in required { for part in r.split(separator: "|") { s.insert(String(part)) } }
    return s
  }
}

/// Specification of an MCP tool.
public struct ToolSpec: Sendable {
  public let name: String
  public let title: String
  public let description: String
  /// Domain group used for configuration and discovery.
  public let group: String
  public let annotation: Annot
  public let params: [Param]
  public let actions: [ActionSpec]

  public init(
    name: String, title: String, description: String, group: String, annotation: Annot,
    params: [Param], actions: [ActionSpec]
  ) {
    self.name = name
    self.title = title
    self.description = description
    self.group = group
    self.annotation = annotation
    self.params = params
    self.actions = actions
  }

  /// True for single-purpose tools: one unnamed action, no `action` parameter required.
  public var isSingle: Bool { actions.count == 1 && actions[0].name.isEmpty }

  public func action(named name: String?) -> ActionSpec? {
    if isSingle { return actions[0] }
    guard let name else { return nil }
    return actions.first { $0.name == name }
  }

  public func param(_ name: String) -> Param? { params.first { $0.name == name } }
}
