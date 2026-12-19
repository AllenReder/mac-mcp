import Foundation

/// Registry of all tools: controls tool/action exposure, builds tools/list, validates arguments, enforces policy, and dispatches calls.
public final class ToolRegistry: @unchecked Sendable {
  public let tools: [ToolSpec]

  /// The 9 tools exposed by default.
  public static let defaultTools: [String] = [
    "access_read", "access_request", "reminders_read", "reminders_write", "calendar_read", "calendar_write",
    "contacts_read", "notes_read", "notes_write",
  ]

  public init(tools: [ToolSpec]) {
    var seen = Set<String>()
    for t in tools {
      precondition(!seen.contains(t.name), "Duplicate tool name: \(t.name)")
      seen.insert(t.name)
      for a in t.actions {
        for f in a.allowedFields { precondition(t.param(f) != nil, "\(t.name).\(a.name) references undefined parameter \(f)") }
      }
    }
    self.tools = tools
  }

  public func tool(named name: String) -> ToolSpec? { tools.first { $0.name == name } }

  /// All valid tool group names.
  public var groups: Set<String> { Set(tools.map(\.group)) }

  /// Validates that tool names, group names, and policy targets referenced in config exist.
  public func validate(config: Config) throws {
    let toolNames = Set(tools.map(\.name))
    let groupNames = groups
    for entry in config.tools {
      if entry == "default" || entry == "all" || toolNames.contains(entry) || groupNames.contains(entry) { continue }
      throw ToolError.invalid(
        "config.toml: unknown tool or group in tools: \"\(entry)\"",
        details: [
          "allowed_groups": .array((["default", "all"] + groupNames.sorted()).map { .string($0) }),
          "allowed_tools": .array(toolNames.sorted().map { .string($0) }),
        ])
    }
    for key in config.policy.keys.sorted() {
      if toolNames.contains(key) { continue }
      let parts = key.split(separator: ".", omittingEmptySubsequences: false)
      if parts.count == 2, let t = tool(named: String(parts[0])), !t.isSingle,
        t.action(named: String(parts[1])) != nil
      {
        continue
      }
      throw ToolError.invalid("config.toml: unknown policy target \"\(key)\"")
    }
  }

  // MARK: - Exposure

  /// Returns true if the tool is enabled by config (by group name, tool name, "default", or "all").
  public func isExposed(_ tool: ToolSpec, config: Config) -> Bool {
    if tool.group == "files" && !config.filesystem.canRead { return false }
    if tool.name == "files_write" && !config.filesystem.canWrite { return false }
    if tool.name == "files_delete" && !config.filesystem.canTrash { return false }
    for entry in config.tools {
      if entry == "all" || entry == tool.name || entry == tool.group { return true }
      if entry == "default" && Self.defaultTools.contains(tool.name) { return true }
    }
    return false
  }

  /// Resolves the authorization policy (allow / confirm / deny) and whether it came explicitly from user config.
  public func policy(_ tool: ToolSpec, _ action: ActionSpec, config: Config) -> (String, Bool) {
    if tool.group == "files" && action.effect != .read {
      return (config.fileChangePolicy(tool: tool.name, action: action.name),
        config.policy["\(tool.name).\(action.name)"] != nil || config.policy[tool.name] != nil)
    }
    if let p = config.policy[action.name.isEmpty ? tool.name : "\(tool.name).\(action.name)"] ?? config.policy[tool.name] {
      return (p, true)
    }
    switch action.effect {
    case .send: return ("confirm", false)
    default: return ("allow", false)
    }
  }

  /// Returns true if the action should be advertised: available on this machine (or unverified with experimental enabled) and not denied by policy.
  public func isVisible(_ tool: ToolSpec, _ action: ActionSpec, config: Config) -> Bool {
    switch action.availability() {
    case .verified: break
    case .unverified: if !config.experimental { return false }
    case .unavailable: return false
    }
    return policy(tool, action, config: config).0 != "deny"
  }

  public func visibleActions(_ tool: ToolSpec, config: Config) -> [ActionSpec] {
    tool.actions.filter { isVisible(tool, $0, config: config) }
  }

  public func exposedTools(config: Config) -> [ToolSpec] {
    tools.filter { isExposed($0, config: config) && !visibleActions($0, config: config).isEmpty }
  }

  // MARK: - tools/list

  public func listJSON(config: Config) -> JSON {
    .array(exposedTools(config: config).map { describe($0, config: config) })
  }

  /// Schema export only. Never grant access to produce the offline catalog.
  public var catalogJSON: JSON {
    var config = Config()
    config.experimental = true
    return .array(tools.map { describe($0, config: config) })
  }

  public func describe(_ tool: ToolSpec, config: Config) -> JSON {
    let actions = visibleActions(tool, config: config)
    var properties: [String: JSON] = [:]
    var required: [JSON] = []
    var visibleFields = Set<String>()
    for a in actions { visibleFields.formUnion(a.allowedFields) }

    if !tool.isSingle {
      properties["action"] = ["type": "string", "enum": .array(actions.map { .string($0.name) })]
      required.append("action")
    } else if let a = actions.first {
      for r in a.required where !r.contains("|") { required.append(.string(r)) }
    }
    for p in tool.params where visibleFields.contains(p.name) {
      properties[p.name] = p.schema
    }

    var text = tool.description
    if tool.isSingle, let a = actions.first {
      let extra = singleConstraints(a)
      if !extra.isEmpty { text += "\n" + extra }
    } else {
      text += "\nActions:"
      for a in actions { text += "\n- " + actionLine(a) }
    }

    var inputSchema: [String: JSON] = [
      "type": "object",
      "additionalProperties": false,
      "properties": .object(properties),
    ]
    if !required.isEmpty { inputSchema["required"] = .array(required) }

    let h = tool.annotation.hints
    return [
      "name": .string(tool.name),
      "title": .string(tool.title),
      "description": .string(text),
      "inputSchema": .object(inputSchema),
      "annotations": [
        "readOnlyHint": .bool(h.readOnly),
        "destructiveHint": .bool(h.destructive),
        "idempotentHint": .bool(h.idempotent),
        "openWorldHint": .bool(h.openWorld),
      ],
    ]
  }

  private func singleConstraints(_ a: ActionSpec) -> String {
    var parts: [String] = []
    let alts = a.required.filter { $0.contains("|") }
    if !alts.isEmpty { parts.append("Required: " + alts.joined(separator: ", ")) }
    if !a.exclusive.isEmpty {
      parts.append("xor: " + a.exclusive.map { $0.joined(separator: "/") }.joined(separator: ", "))
    }
    if case .unverified = a.availability() { parts.append("[experimental]") }
    return parts.joined(separator: "; ")
  }

  private func actionLine(_ a: ActionSpec) -> String {
    var sig = (a.required + a.optional.map { $0 + "?" }).joined(separator: ",")
    if !a.exclusive.isEmpty {
      let x = "xor:" + a.exclusive.map { $0.joined(separator: "/") }.joined(separator: ",")
      sig = sig.isEmpty ? x : "\(sig); \(x)"
    }
    var s = "\(a.name)(\(sig)): \(a.summary)"
    if case .unverified = a.availability() { s += " [experimental]" }
    return s
  }

  // MARK: - tools/call

  /// Dispatches a tool call, returning nil if the tool does not exist (handled as a JSON-RPC error at the protocol layer).
  public func call(
    name: String, arguments: [String: JSON], config: Config,
    makeContext: (ToolSpec, ActionSpec) -> ToolContext
  ) async -> ToolResult? {
    guard let tool = tool(named: name) else { return nil }
    do {
      guard isExposed(tool, config: config) else {
        if tool.group == "files" {
          throw ToolError(.disabledByConfig, "File access is disabled",
            fix: "Select files in tools, enable [filesystem] and configure the appropriate read, write or delete roots locally.")
        }
        throw ToolError(
          .disabledByConfig, "Tool \(name) is not enabled",
          fix: "Add \"\(name)\" or group \"\(tool.group)\" to tools in \(Config.path)")
      }
      let (action, args) = try validate(tool, arguments, config: config)
      // Retries with the same request_id return the cached result without prompting again (already confirmed and will not re-execute)
      if tool.group != "files", let rid = try args.string("request_id"),
        let cached = await IdempotencyCache.shared.lookup(
          IdempotencyCache.key(tool: tool.name, action: action.name, requestID: rid))
      {
        return cached
      }
      let ctx = makeContext(tool, action)
      for p in action.permissions { try await ctx.require(p) }
      try await authorize(tool, action, args, ctx: ctx, config: config)
      return try await action.handler(args, ctx)
    } catch {
      return Self.errorResult(error.asToolError)
    }
  }

  public static func errorResult(_ e: ToolError) -> ToolResult {
    var r = ToolResult(["error": e.json], summary: "Error \(e.code.rawValue): \(e.message)" + (e.fix.map { ". Fix: \($0)" } ?? ""))
    r.isError = true
    return r
  }

  public func validate(_ tool: ToolSpec, _ arguments: [String: JSON], config: Config) throws -> (ActionSpec, Args) {
    var fields = arguments
    let action: ActionSpec
    if tool.isSingle {
      action = tool.actions[0]
      if fields["action"] != nil, tool.param("action") == nil {
        throw ToolError.invalid("\(tool.name) is a single-purpose tool and does not accept action")
      }
      guard isVisible(tool, action, config: config) else { throw hiddenError(tool, action, config: config) }
    } else {
      guard let name = fields["action"]?.stringValue else {
        throw ToolError.invalid("Missing action", details: ["allowed": .array(visibleActions(tool, config: config).map { .string($0.name) })])
      }
      guard let a = tool.action(named: name) else {
        throw ToolError.invalid(
          "Unknown action: \(name)", details: ["allowed": .array(visibleActions(tool, config: config).map { .string($0.name) })])
      }
      guard isVisible(tool, a, config: config) else { throw hiddenError(tool, a, config: config) }
      action = a
      fields.removeValue(forKey: "action")
    }

    let allowed = action.allowedFields
    let extra = fields.keys.filter { !allowed.contains($0) }.sorted()
    if !extra.isEmpty {
      throw ToolError.invalid(
        "\(action.name.isEmpty ? tool.name : action.name) does not accept these fields: \(extra.joined(separator: ", "))",
        details: ["unexpected": .array(extra.map { .string($0) }), "allowed": .array(allowed.sorted().map { .string($0) })])
    }
    for r in action.required {
      let parts = r.split(separator: "|").map(String.init)
      let present = parts.filter { fields[$0] != nil && !fields[$0]!.isNull }
      if present.isEmpty {
        throw ToolError.invalid(parts.count == 1 ? "Missing \(r)" : "At least one of \(parts.joined(separator: ", ")) is required")
      }
    }
    for group in action.exclusive {
      let present = group.filter { fields[$0] != nil && !fields[$0]!.isNull }
      if present.count > 1 { throw ToolError.invalid("\(present.joined(separator: ", ")) cannot be provided together") }
    }
    for (k, v) in fields {
      if let p = tool.param(k), let e = p.check(v) { throw ToolError.invalid(e) }
    }
    return (action, Args(fields))
  }

  /// Builds the error for a hidden action: unverified, unavailable, or disabled by config.
  private func hiddenError(_ tool: ToolSpec, _ a: ActionSpec, config: Config) -> ToolError {
    let label = a.name.isEmpty ? tool.name : "\(tool.name).\(a.name)"
    switch a.availability() {
    case .unverified(let why):
      return ToolError(.unsupported, "\(label) is unverified: \(why)", fix: "Set experimental = true in config to try it")
    case .unavailable(let why):
      return ToolError(.unsupported, "\(label) is unavailable on this machine: \(why)")
    case .verified:
      return ToolError(
        .disabledByConfig, "\(label) is disabled by config",
        fix: "Set \"\(label)\" to \"confirm\" or \"allow\" under [policy] in \(Config.path)")
    }
  }

  private func authorize(_ tool: ToolSpec, _ action: ActionSpec, _ args: Args, ctx: ToolContext, config: Config)
    async throws
  {
    let (p, explicit) = policy(tool, action, config: config)
    switch p {
    case "deny":
      let label = action.name.isEmpty ? tool.name : "\(tool.name).\(action.name)"
      throw ToolError(.disabledByConfig, "\(label) is disabled by config")
    case "confirm":
      var message: String?
      switch action.confirm {
      case .inHandler: return
      case .never: break
      case .always(let m): message = m
      case .when(let check): message = try await check(args, ctx)
      }
      try await ctx.requireConfirmation(message ?? genericMessage(tool, action, args))
    default:
      if explicit { return }
      switch action.confirm {
      case .never, .inHandler: return
      case .always(let m): try await ctx.requireConfirmation(m)
      case .when(let check):
        if let m = try await check(args, ctx) { try await ctx.requireConfirmation(m) }
      }
    }
  }

  private func genericMessage(_ tool: ToolSpec, _ action: ActionSpec, _ args: Args) -> String {
    let body = JSON.object(args.raw).encoded(pretty: true)
    let clipped = body.count > 1500 ? String(body.prefix(1500)) + "…" : body
    return "\(action.summary)\n\n\(clipped)"
  }
}
