import Foundation

/// Parameter type used to generate JSON Schema and perform shallow type validation before dispatch.
public indirect enum ParamType: Sendable {
  case string
  case integer
  case number
  case boolean
  case enumeration([String])
  case array(ParamType)
  /// Arbitrary object whose shape is documented in the description and validated by the handler.
  case object
  /// Custom schema whose runtime type check uses `check`.
  case custom(schema: JSON, check: JSONKind)

  public enum JSONKind: Sendable { case string, number, boolean, array, object, stringOrObject, boolOrString, any }

  public var schema: JSON {
    switch self {
    case .string: return ["type": "string"]
    case .integer: return ["type": "integer"]
    case .number: return ["type": "number"]
    case .boolean: return ["type": "boolean"]
    case .enumeration(let values): return ["type": "string", "enum": .array(values.map { .string($0) })]
    case .array(let item): return ["type": "array", "items": item.schema]
    case .object: return ["type": "object"]
    case .custom(let schema, _): return schema
    }
  }

  /// Checks whether a non-null value matches this type, returning an error message on mismatch.
  public func check(_ value: JSON, path: String) -> String? {
    switch (self, value) {
    case (.string, .string), (.boolean, .bool), (.number, .number), (.object, .object):
      return nil
    case (.integer, .number(let n)):
      return n.rounded() == n ? nil : "\(path) must be an integer"
    case (.enumeration(let values), .string(let s)):
      return values.contains(s) ? nil : "\(path) must be one of \(values.joined(separator: ", ")); got \(s)"
    case (.array(let item), .array(let items)):
      for (i, v) in items.enumerated() {
        if v.isNull { return "\(path)[\(i)] must not be null" }
        if let e = item.check(v, path: "\(path)[\(i)]") { return e }
      }
      return nil
    case (.custom(_, let kind), _):
      switch (kind, value) {
      case (.any, _), (.string, .string), (.number, .number), (.boolean, .bool), (.array, .array),
        (.object, .object), (.stringOrObject, .string), (.stringOrObject, .object),
        (.boolOrString, .bool), (.boolOrString, .string):
        return nil
      default:
        return "\(path) has invalid type (got \(value.typeName))"
      }
    default:
      return "\(path) must be of type \(expectedName); got \(value.typeName)"
    }
  }

  var expectedName: String {
    switch self {
    case .string, .enumeration: return "string"
    case .integer: return "integer"
    case .number: return "number"
    case .boolean: return "boolean"
    case .array: return "array"
    case .object: return "object"
    case .custom: return "custom"
    }
  }
}

/// Definition of a tool parameter.
public struct Param: Sendable {
  public let name: String
  public let type: ParamType
  public let description: String
  public let nullable: Bool
  public let minimum: Double?
  public let exclusiveMinimum: Double?
  public let maximum: Double?
  public let minItems: Int?
  public let maxItems: Int?
  public let maxLength: Int?

  public init(
    _ name: String,
    _ type: ParamType,
    _ description: String = "",
    nullable: Bool = false,
    minimum: Double? = nil,
    exclusiveMinimum: Double? = nil,
    maximum: Double? = nil,
    minItems: Int? = nil,
    maxItems: Int? = nil,
    maxLength: Int? = nil
  ) {
    self.name = name
    self.type = type
    self.description = description
    self.nullable = nullable
    self.minimum = minimum
    self.exclusiveMinimum = exclusiveMinimum
    self.maximum = maximum
    self.minItems = minItems
    self.maxItems = maxItems
    self.maxLength = maxLength
  }

  /// Generates the full JSON Schema (including type, bounds, nullability, and description).
  public var schema: JSON {
    guard case .object(var o) = type.schema else { return type.schema }
    if let minimum { o["minimum"] = .number(minimum) }
    if let exclusiveMinimum { o["exclusiveMinimum"] = .number(exclusiveMinimum) }
    if let maximum { o["maximum"] = .number(maximum) }
    if let minItems { o["minItems"] = .number(Double(minItems)) }
    if let maxItems { o["maxItems"] = .number(Double(maxItems)) }
    if let maxLength { o["maxLength"] = .number(Double(maxLength)) }
    if nullable {
      if case .string(let t)? = o["type"] {
        o["type"] = .array([.string(t), "null"])
      } else if case .array(var branches)? = o["anyOf"] {
        branches.append(["type": "null"])
        o["anyOf"] = .array(branches)
      }
      if case .array(var vals)? = o["enum"], !vals.contains(.null) {
        vals.append(.null)
        o["enum"] = .array(vals)
      }
    }
    if !description.isEmpty { o["description"] = .string(description) }
    return .object(o)
  }

  /// Validates a parameter value (nullability, type, and bounds).
  public func check(_ value: JSON) -> String? {
    if value.isNull { return nullable ? nil : "\(name) must not be null" }
    if let err = type.check(value, path: name) { return err }
    switch value {
    case .number(let n):
      if let minimum, n < minimum { return "\(name) must be >= \(Self.formatNum(minimum))" }
      if let exclusiveMinimum, n <= exclusiveMinimum { return "\(name) must be > \(Self.formatNum(exclusiveMinimum))" }
      if let maximum, n > maximum { return "\(name) must be <= \(Self.formatNum(maximum))" }
    case .array(let a):
      if let minItems, a.count < minItems {
        return "\(name) must have at least \(minItems) \(minItems == 1 ? "item" : "items")"
      }
      if let maxItems, a.count > maxItems {
        return "\(name) accepts at most \(maxItems) \(maxItems == 1 ? "item" : "items")"
      }
    case .string(let s):
      if let maxLength, s.count > maxLength { return "\(name) must be at most \(maxLength) characters" }
    default: break
    }
    return nil
  }

  private static func formatNum(_ n: Double) -> String {
    n.rounded() == n ? String(Int64(n)) : String(n)
  }
}

/// Shared JSON Schemas for common parameter types.
public enum Schemas {
  public static let dateTime: JSON = ["type": "string"]

  public static let range: JSON = [
    "type": "object",
    "additionalProperties": false,
    "properties": ["start": dateTime, "end": dateTime],
  ]

  public static let weekday: JSON = ["type": "string", "enum": ["MO", "TU", "WE", "TH", "FR", "SA", "SU"]]

  public static let recurrence: JSON = [
    "type": "object",
    "additionalProperties": false,
    "required": ["freq"],
    "properties": [
      "freq": ["type": "string", "enum": ["daily", "weekly", "monthly", "yearly"]],
      "interval": ["type": "integer", "minimum": 1],
      "by_weekday": ["type": "array", "items": weekday],
      "by_month_day": ["type": "array", "items": ["type": "integer"]],
      "by_month": ["type": "array", "items": ["type": "integer"]],
      "by_set_pos": ["type": "array", "items": ["type": "integer"]],
      "until": dateTime,
      "count": ["type": "integer", "minimum": 1],
    ],
  ]

  public static let place: JSON = [
    "anyOf": [
      ["type": "string", "enum": ["current"]],
      ["type": "object", "additionalProperties": false, "required": ["query"], "properties": ["query": ["type": "string"]]],
      [
        "type": "object", "additionalProperties": false, "required": ["lat", "lon"],
        "properties": [
          "lat": ["type": "number", "minimum": -90, "maximum": 90],
          "lon": ["type": "number", "minimum": -180, "maximum": 180],
          "name": ["type": "string"],
        ],
      ],
    ]
  ]

  public static let alarm: JSON = [
    "type": "object",
    "additionalProperties": false,
    "description": "One of {at}, {before_minutes}, or {place,on,radius_m?}",
    "properties": [
      "at": dateTime,
      "before_minutes": ["type": "number"],
      "place": place,
      "on": ["type": "string", "enum": ["arrive", "leave"]],
      "radius_m": ["type": "number"],
    ],
  ]
}

extension Param {
  // Common parameters
  public static func ids(_ prefix: String = "") -> Param {
    Param("ids", .array(.string), prefix, minItems: 1, maxItems: 100)
  }
  public static func id(_ prefix: String = "") -> Param {
    Param("id", .string, prefix)
  }
  public static let limit = Param("limit", .integer, "Default 50", minimum: 1, maximum: 200)
  public static let cursor = Param("cursor", .string)
  public static let requestID = Param("request_id", .string)
  public static let ifVersion = Param("if_version", .string)
  public static func fields(_ allowed: [String]? = nil, _ description: String = "") -> Param {
    Param("fields", allowed.map { .array(.enumeration($0)) } ?? .array(.string), description)
  }

  public static func dateTime(_ name: String, _ description: String = "", nullable: Bool = false) -> Param {
    Param(name, .string, description, nullable: nullable)
  }
  public static func range(_ name: String, _ description: String = "[start, end)") -> Param {
    Param(name, .custom(schema: Schemas.range, check: .object), description)
  }
  public static func place(_ name: String, _ description: String = "") -> Param {
    Param(name, .custom(schema: Schemas.place, check: .stringOrObject), description)
  }
  public static func recurrence(nullable: Bool = false) -> Param {
    Param("recurrence", .custom(schema: Schemas.recurrence, check: .object), "until or count", nullable: nullable)
  }
  public static func alarms(nullable: Bool = false) -> Param {
    Param("alarms", .custom(schema: ["type": "array", "items": Schemas.alarm], check: .array), "", nullable: nullable)
  }
}
