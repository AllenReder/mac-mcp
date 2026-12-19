import Foundation

/// Interface spec export (`mac-mcp spec`) so external implementations (such as simulators or evaluation harnesses)
/// can validate arguments and advertise tools from the same definition.
///
/// Unlike tools/list, which only exposes client-facing schemas and descriptions, spec also includes each action's
/// required / optional / exclusive fields, effect, recoverable flag, confirm kind, availability, and permissions.
/// `confirm` exports only its kind (never / always / when) and static message; `when` predicates remain in each action's definition.
extension ToolRegistry {
  public static let specVersion = 1

  /// - Parameters:
  ///   - config: Controls which tools and actions appear in `tools_list` (using the same config.toml keeps prompts identical to a live host).
  ///   - serverVersion: The mac-mcp version string.
  ///   - instructions: Server instructions returned to the client during initialize.
  public func specJSON(config: Config, serverVersion: String, instructions: String, fullCatalog: Bool = false) -> JSON {
    [
      "spec_version": .number(Double(Self.specVersion)),
      "server_version": .string(serverVersion),
      "instructions": .string(instructions),
      "default_tools": .array(Self.defaultTools.map { .string($0) }),
      "error_codes": .array(ErrorCode.allCases.map { .string($0.rawValue) }),
      "tools": .array(tools.map(specJSON)),
      "tools_list": fullCatalog ? catalogJSON : listJSON(config: config),
    ]
  }

  func specJSON(_ tool: ToolSpec) -> JSON {
    let h = tool.annotation.hints
    return [
      "name": .string(tool.name),
      "title": .string(tool.title),
      "description": .string(tool.description),
      "group": .string(tool.group),
      "single": .bool(tool.isSingle),
      "annotation": [
        "code": .string(tool.annotation.rawValue),
        "readOnlyHint": .bool(h.readOnly),
        "destructiveHint": .bool(h.destructive),
        "idempotentHint": .bool(h.idempotent),
        "openWorldHint": .bool(h.openWorld),
      ],
      "params": .array(
        tool.params.map { p in
          [
            "name": .string(p.name), "schema": p.schema, "type": p.type.specJSON,
            "nullable": .bool(p.nullable),
            "description": .string(p.description),
          ]
        }),
      "actions": .array(tool.actions.map(specJSON)),
    ]
  }

  func specJSON(_ a: ActionSpec) -> JSON {
    var o: [String: JSON] = [
      "name": .string(a.name),
      "summary": .string(a.summary),
      "required": .array(a.required.map { .string($0) }),
      "optional": .array(a.optional.map { .string($0) }),
      "exclusive": .array(a.exclusive.map { g in .array(g.map { .string($0) }) }),
      "effect": .string(a.effect.rawValue),
      "recoverable": .bool(a.recoverable),
      "permissions": .array(a.permissions.map { .string($0.description) }),
    ]
    switch a.confirm {
    case .never: o["confirm"] = ["kind": "never"]
    case .always(let text): o["confirm"] = ["kind": "always", "text": .string(text)]
    case .when, .inHandler: o["confirm"] = ["kind": "when"]
    }
    switch a.availability() {
    case .verified: o["availability"] = ["status": "verified"]
    case .unverified(let why): o["availability"] = ["status": "unverified", "reason": .string(why)]
    case .unavailable(let why): o["availability"] = ["status": "unavailable", "reason": .string(why)]
    }
    if let e = a.example { o["example"] = .string(e) }
    return .object(o)
  }
}

extension ParamType {
  /// Shallow pre-call type-checking descriptor (mirrors `ParamType.check`); custom types check only `check`.
  var specJSON: JSON {
    switch self {
    case .string: return ["kind": "string"]
    case .integer: return ["kind": "integer"]
    case .number: return ["kind": "number"]
    case .boolean: return ["kind": "boolean"]
    case .enumeration(let values): return ["kind": "enum", "values": .array(values.map { .string($0) })]
    case .array(let item): return ["kind": "array", "items": item.specJSON]
    case .object: return ["kind": "object"]
    case .custom(_, let check):
      let name: String =
        switch check {
        case .string: "string"
        case .number: "number"
        case .boolean: "boolean"
        case .array: "array"
        case .object: "object"
        case .stringOrObject: "string_or_object"
        case .boolOrString: "bool_or_string"
        case .any: "any"
        }
      return ["kind": "custom", "check": .string(name)]
    }
  }
}
