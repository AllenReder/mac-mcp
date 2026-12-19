import Foundation
import Testing

@testable import MacMCPCore
@testable import MacMCPDomains

private func allConfig() throws -> Config {
  try Config.parse("""
    tools = ["all"]
    experimental = true
    [filesystem]
    enabled = true
    read_roots = ["/example"]
    write_roots = ["/example/out"]
    delete_roots = ["/example/out"]
    """)
}

private func repoRoot() -> URL {
  URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()
}

/// Generates a minimal valid value satisfying the given Param schema.
private func sampleValue(for p: Param) -> JSON {
  switch p.type {
  case .string:
    return .string("sample")
  case .integer:
    let n = Int(ceil(max(p.minimum ?? 1, (p.exclusiveMinimum ?? 0) + 1)))
    return .number(Double(n))
  case .number:
    let n = max(p.minimum ?? 1, (p.exclusiveMinimum ?? 0) + 1)
    return .number(n)
  case .boolean:
    return .bool(true)
  case .enumeration(let values):
    return .string(values[0])
  case .array(let item):
    let count = max(p.minItems ?? 1, 1)
    let elem = sampleValue(for: Param(p.name + "_item", item))
    return .array(Array(repeating: elem, count: count))
  case .object:
    return .object([:])
  case .custom(_, let kind):
    switch kind {
    case .string, .stringOrObject, .boolOrString, .any: return .string("current")
    case .number: return .number(1)
    case .boolean: return .bool(true)
    case .array: return .array([.object(["before_minutes": 5])])
    case .object: return .object(["start": "09:00", "end": "18:00"])
    }
  }
}

/// Generates a value guaranteed to violate the Param's expected type.
private func wrongTypeValue(for p: Param) -> JSON? {
  switch p.type {
  case .string, .enumeration: return .number(42)
  case .integer: return .number(1.5)
  case .number: return .string("not-a-number")
  case .boolean: return .string("true")
  case .array: return .string("not-an-array")
  case .object: return .array([])
  case .custom(_, let kind):
    switch kind {
    case .any: return nil
    case .string, .stringOrObject: return .number(42)
    case .boolOrString: return .number(42)
    case .number: return .string("x")
    case .boolean: return .number(1)
    case .array: return .object([:])
    case .object: return .string("x")
    }
  }
}

/// Generates valid arguments satisfying an action's required and exclusive rules.
private func validPayload(tool: ToolSpec, action: ActionSpec) -> [String: JSON] {
  var args: [String: JSON] = [:]
  if !tool.isSingle { args["action"] = .string(action.name) }
  for req in action.required {
    let key = String(req.split(separator: "|")[0])
    if let p = tool.param(key) { args[key] = sampleValue(for: p) }
  }
  return args
}

/// Checks whether a JSON Schema node permits null.
private func schemaAllowsNull(_ schema: JSON) -> Bool {
  if let types = schema["type"]?.arrayValue, types.contains("null") { return true }
  if let branches = schema["anyOf"]?.arrayValue, branches.contains(where: { $0["type"] == "null" }) { return true }
  return false
}

// MARK: - 1. Inventory, Client Compatibility & Zero-Redundancy Gates

@Test func toolInventoryAndClientCompatibility() throws {
  let registry = ToolRegistry(tools: AllTools.make())
  #expect(registry.tools.count == 26)
  #expect(registry.tools.reduce(0) { $0 + $1.actions.count } == 88)
  #expect(registry.tools.reduce(0) { $0 + $1.params.count } == 243)
  #expect(ToolRegistry.defaultTools.count == 9)

  let cfg = try allConfig()
  let list = try #require(registry.listJSON(config: cfg).arrayValue)
  #expect(registry.catalogJSON == .array(list))
  #expect(list.count == 26)
  #expect(list.reduce(0) { $0 + ($1["inputSchema"]?["properties"]?.objectValue?.count ?? 0) } == 262)

  var nullableCount = 0
  for (tool, entry) in zip(registry.tools, list) {
    let name = try #require(entry["name"]?.stringValue)
    #expect(name == tool.name)
    let desc = try #require(entry["description"]?.stringValue)
    #expect(!desc.isEmpty)
    #expect(entry["outputSchema"] == nil, "\(name) must not emit empty outputSchema")
    #expect(entry["annotations"]?["title"] == nil, "\(name) must not duplicate title in annotations")

    let input = try #require(entry["inputSchema"])
    #expect(input["type"] == "object")
    #expect(input["additionalProperties"] == false, "\(name) must set additionalProperties: false")
    // Compatibility with mainstream MCP clients: forbid top-level oneOf / allOf / $ref
    #expect(input["oneOf"] == nil && input["allOf"] == nil && input["$ref"] == nil)

    let props = try #require(input["properties"]?.objectValue)
    for (k, propSchema) in props {
      if let d = propSchema["description"]?.stringValue {
        #expect(!d.contains("(used by "), "\(name).\(k) must not contain redundant (used by ...) suffix")
      }
    }

    if tool.isSingle {
      let a = tool.actions[0]
      #expect(!desc.contains("\n\n\(a.summary)"), "\(name) must not duplicate single-action summary")
      let expectedReq = a.required.filter { !$0.contains("|") }.map { JSON.string($0) }
      if expectedReq.isEmpty {
        #expect(input["required"] == nil)
      } else {
        #expect(input["required"]?.arrayValue == expectedReq)
      }
    } else {
      #expect(input["required"]?.arrayValue == ["action"])
      let rawEnum = props["action"]?["enum"]?.arrayValue?.compactMap(\.stringValue)
      let actionEnum = try #require(rawEnum)
      #expect(actionEnum == tool.actions.map(\.name))
    }

    for p in tool.params {
      let ps = try #require(props[p.name], "\(name) missing property \(p.name)")
      #expect(schemaAllowsNull(ps) == p.nullable, "\(name).\(p.name) schema nullability mismatch")
      if p.nullable {
        nullableCount += 1
        if let vals = ps["enum"]?.arrayValue {
          #expect(vals.contains(.null), "\(name).\(p.name) nullable enum must include null")
        }
      }
    }
  }
  // reminders_write(6) + calendar_write(5) + contacts_write(13) + mail_write(3) = 27
  #expect(nullableCount == 27)

  // No CJK characters allowed in model-facing tool definitions
  let encoded = JSON.array(list).encoded()
  let cjk = try Regex(#"[\u4E00-\u9FFF\u3000-\u303F\uFF00-\uFFEF]"#)
  #expect(encoded.firstMatch(of: cjk) == nil)
}

// MARK: - 2. Full-Surface Schema ↔ ToolRegistry.validate Contract & Negative Tests

@Test func schemaMatchesRuntimeValidationAcrossAllToolsActionsAndParams() throws {
  let registry = ToolRegistry(tools: AllTools.make())
  let cfg = try allConfig()

  for tool in registry.tools {
    let described = registry.describe(tool, config: cfg)
    let props = try #require(described["inputSchema"]?["properties"]?.objectValue)

    for action in tool.actions {
      let base = validPayload(tool: tool, action: action)

      // Valid baseline must pass
      let (matched, _) = try registry.validate(tool, base, config: cfg)
      #expect(matched.name == action.name)

      // 1) Unknown fields must be rejected (matches additionalProperties: false)
      var withExtra = base
      withExtra["__unexpected_field__"] = "x"
      #expect(throws: ToolError.self, "\(tool.name).\(action.name) should reject unknown field") {
        _ = try registry.validate(tool, withExtra, config: cfg)
      }

      // 2) Each required clause must fail when missing or all null
      for req in action.required {
        let parts = req.split(separator: "|").map(String.init)
        var missing = base
        for k in parts { missing.removeValue(forKey: k) }
        #expect(throws: ToolError.self, "\(tool.name).\(action.name) should reject missing \(req)") {
          _ = try registry.validate(tool, missing, config: cfg)
        }
        var nulled = base
        for k in parts { nulled[k] = .null }
        #expect(throws: ToolError.self, "\(tool.name).\(action.name) should reject null \(req)") {
          _ = try registry.validate(tool, nulled, config: cfg)
        }
      }

      // 3) Passing multiple fields from an exclusive group must be rejected
      for group in action.exclusive where group.count >= 2 {
        var both = base
        for k in group {
          if let p = tool.param(k) { both[k] = sampleValue(for: p) }
        }
        #expect(throws: ToolError.self, "\(tool.name).\(action.name) should reject exclusive \(group)") {
          _ = try registry.validate(tool, both, config: cfg)
        }
      }

      // 4) Exercise every allowed parameter: type, nullability, enum, and boundary negative cases
      let reqSingles = Set(action.required.filter { !$0.contains("|") })
      let reqAltMembers = Set(action.required.flatMap { $0.split(separator: "|").map(String.init) })
      let exclusivePeers: [String: Set<String>] = {
        var map: [String: Set<String>] = [:]
        for g in action.exclusive {
          let s = Set(g)
          for k in g { map[k, default: []].formUnion(s.subtracting([k])) }
        }
        return map
      }()

      for field in action.allowedFields.sorted() {
        let p = try #require(tool.param(field))
        let schema = try #require(props[field])

        // Build a baseline without fields mutually exclusive with this field
        var cleanBase = base
        for peer in exclusivePeers[field] ?? [] { cleanBase.removeValue(forKey: peer) }
        // If clearing exclusive peers empties a required `a|b` clause, this field is the remaining alternative
        let canTestOptionalNull = !reqSingles.contains(field) && !(reqAltMembers.contains(field) && cleanBase[field] != nil)

        // 4a) Nullability positive/negative check (optional fields only)
        if canTestOptionalNull {
          var withNull = cleanBase
          withNull[field] = .null
          if p.nullable {
            _ = try registry.validate(tool, withNull, config: cfg)
          } else {
            #expect(throws: ToolError.self, "\(tool.name).\(action.name).\(field) must reject null") {
              _ = try registry.validate(tool, withNull, config: cfg)
            }
          }
        }

        // 4b) Wrong type must be rejected
        if let bad = wrongTypeValue(for: p) {
          var withBad = cleanBase
          withBad[field] = bad
          #expect(throws: ToolError.self, "\(tool.name).\(action.name).\(field) must reject wrong type") {
            _ = try registry.validate(tool, withBad, config: cfg)
          }
        }

        // 4c) Out-of-enum value must be rejected
        if case .enumeration = p.type {
          var withBadEnum = cleanBase
          withBadEnum[field] = .string("__invalid_enum__")
          #expect(throws: ToolError.self, "\(tool.name).\(action.name).\(field) must reject bad enum") {
            _ = try registry.validate(tool, withBadEnum, config: cfg)
          }
        }

        // 4d) Numeric bounds
        if let minVal = schema["minimum"]?.doubleValue {
          var below = cleanBase
          below[field] = .number(minVal - (p.type.expectedName == "integer" ? 1 : 0.1))
          #expect(throws: ToolError.self, "\(tool.name).\(action.name).\(field) must reject < minimum") {
            _ = try registry.validate(tool, below, config: cfg)
          }
          var atMin = cleanBase
          atMin[field] = .number(minVal)
          _ = try registry.validate(tool, atMin, config: cfg)
        }
        if let eminVal = schema["exclusiveMinimum"]?.doubleValue {
          var atEmin = cleanBase
          atEmin[field] = .number(eminVal)
          #expect(throws: ToolError.self, "\(tool.name).\(action.name).\(field) must reject == exclusiveMinimum") {
            _ = try registry.validate(tool, atEmin, config: cfg)
          }
        }
        if let maxVal = schema["maximum"]?.doubleValue {
          var above = cleanBase
          above[field] = .number(maxVal + (p.type.expectedName == "integer" ? 1 : 0.1))
          #expect(throws: ToolError.self, "\(tool.name).\(action.name).\(field) must reject > maximum") {
            _ = try registry.validate(tool, above, config: cfg)
          }
          var atMax = cleanBase
          atMax[field] = .number(maxVal)
          _ = try registry.validate(tool, atMax, config: cfg)
        }

        // 4e) Array length bounds
        if let minItems = schema["minItems"]?.intValue, minItems > 0 {
          var tooFew = cleanBase
          tooFew[field] = .array([])
          #expect(throws: ToolError.self, "\(tool.name).\(action.name).\(field) must reject < minItems") {
            _ = try registry.validate(tool, tooFew, config: cfg)
          }
        }
        if let maxItems = schema["maxItems"]?.intValue {
          let elem: JSON =
            if case .array(let item) = p.type { sampleValue(for: Param("x", item)) } else { .string("x") }
          var tooMany = cleanBase
          tooMany[field] = .array(Array(repeating: elem, count: maxItems + 1))
          #expect(throws: ToolError.self, "\(tool.name).\(action.name).\(field) must reject > maxItems") {
            _ = try registry.validate(tool, tooMany, config: cfg)
          }
        }

        // 4f) String length bounds
        if let maxLen = schema["maxLength"]?.intValue {
          var tooLong = cleanBase
          tooLong[field] = .string(String(repeating: "a", count: maxLen + 1))
          #expect(throws: ToolError.self, "\(tool.name).\(action.name).\(field) must reject > maxLength") {
            _ = try registry.validate(tool, tooLong, config: cfg)
          }
        }
      }
    }
  }
}

// MARK: - 3. Config ↔ ToolRegistry Semantic Validation

@Test func configRegistryValidation() throws {
  let registry = ToolRegistry(tools: AllTools.make())

  let ok = try Config.parse("""
    tools = ["default", "comms", "media", "notify", "reminders_delete"]
    experimental = true
    [policy]
    mail_send = "confirm"
    "reminders_delete.list" = "deny"
    calendar_write.update = "allow"
    [files]
    roots = ["~"]
    """)
  try registry.validate(config: ok)

  let invalidCases = [
    "tools = [\"reminders\"]",
    "tools = [\"nonexistent_tool\"]",
    "[policy]\nnonexistent_tool = \"deny\"",
    "[policy]\n\"reminders_read.nonexistent\" = \"deny\"",
    "[policy]\n\"mail_send.send\" = \"allow\"",
  ]
  for raw in invalidCases {
    let parsed = try Config.parse(raw)
    #expect(throws: ToolError.self, "Expected registry.validate to reject: \(raw)") {
      try registry.validate(config: parsed)
    }
  }
}

// MARK: - 4. Bilingual README ↔ Spec & Single-Source-of-Truth Drift Gates

@Test func readmeAndResourcesMatchSpecWithoutDrift() throws {
  let root = repoRoot()
  let registry = ToolRegistry(tools: AllTools.make())

  // 1) Single source of truth: Info.plist and agent.plist template
  let infoPath = root.appendingPathComponent("Resources/Info.plist")
  let infoData = try Data(contentsOf: infoPath)
  let info = try #require(try PropertyListSerialization.propertyList(from: infoData, format: nil) as? [String: Any])
  let bundleID = try #require(info["CFBundleIdentifier"] as? String)
  let version = try #require(info["CFBundleShortVersionString"] as? String)
  #expect(!bundleID.isEmpty && !version.isEmpty)

  let agentTemplate = try String(contentsOf: root.appendingPathComponent("Resources/agent.plist"), encoding: .utf8)
  #expect(agentTemplate.contains("__AGENT_LABEL__"))
  #expect(agentTemplate.contains("__BUNDLE_ID__"))

  // 2) Bilingual READMEs stay in sync with the current ToolRegistry
  let experimentalNames: Set<String> = {
    var names = Set<String>()
    for t in registry.tools {
      for a in t.actions {
        if case .unverified = a.availability() {
          names.insert(a.name.isEmpty ? t.name : a.name)
        }
      }
    }
    return names
  }()

  for readmeName in ["README.md", "README.zh-CN.md"] {
    let text = try String(contentsOf: root.appendingPathComponent(readmeName), encoding: .utf8)
    // Every tool appears in the Tools table with its matching group
    let tableRows = text.components(separatedBy: .newlines).filter { $0.hasPrefix("|") }
    for t in registry.tools {
      let row = tableRows.first { $0.contains("`\(t.name)`") }
      #expect(row != nil, "\(readmeName) missing tool `\(t.name)` in Tools table")
      #expect(row?.contains("`\(t.group)`") == true, "\(readmeName) tool `\(t.name)` group mismatch (expected `\(t.group)`)")
    }
    // Default tools list is complete
    for name in ToolRegistry.defaultTools {
      let defaultLine = text.components(separatedBy: .newlines).first {
        $0.contains("`\"default\"`") && $0.contains("`access_read`")
      }
      #expect(defaultLine?.contains("`\(name)`") == true, "\(readmeName) default tools line missing `\(name)`")
    }
    // Experimental actions are all listed
    let expLine = text.components(separatedBy: .newlines).first { $0.contains("`experimental = true`") }
    #expect(expLine != nil, "\(readmeName) missing experimental actions note")
    for name in experimentalNames {
      #expect(expLine?.contains("`\(name)`") == true, "\(readmeName) experimental note missing `\(name)`")
    }
    // Release upgrade instructions must uninstall the old LaunchAgent before removing the old .app
    let uninstallIdx = text.range(of: "mac-mcp uninstall || true")?.lowerBound
    let rmIdx = text.range(of: "rm -rf ~/Applications/mac-mcp.app && ditto")?.lowerBound
    #expect(uninstallIdx != nil && rmIdx != nil && uninstallIdx! < rmIdx!, "\(readmeName) upgrade flow must unregister before replacing .app")
    // Uninstall instructions must not hardcode the bundle ID or LaunchAgent label
    #expect(!text.contains(bundleID), "\(readmeName) must not hardcode bundle/agent ID")
  }
}
