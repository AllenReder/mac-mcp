import Foundation

/// JSON value used for protocol messages, tool arguments, and tool results.
public enum JSON: Equatable, Sendable {
  case null
  case bool(Bool)
  case number(Double)
  case string(String)
  case array([JSON])
  case object([String: JSON])
}

// MARK: - Literals

extension JSON: ExpressibleByNilLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral,
  ExpressibleByFloatLiteral, ExpressibleByStringLiteral, ExpressibleByArrayLiteral,
  ExpressibleByDictionaryLiteral
{
  public init(nilLiteral: ()) { self = .null }
  public init(booleanLiteral value: Bool) { self = .bool(value) }
  public init(integerLiteral value: Int) { self = .number(Double(value)) }
  public init(floatLiteral value: Double) { self = .number(value) }
  public init(stringLiteral value: String) { self = .string(value) }
  public init(arrayLiteral elements: JSON...) { self = .array(elements) }
  public init(dictionaryLiteral elements: (String, JSON)...) {
    var dict: [String: JSON] = [:]
    for (k, v) in elements { dict[k] = v }
    self = .object(dict)
  }
}

// MARK: - Accessors

extension JSON {
  public subscript(key: String) -> JSON? {
    if case .object(let o) = self { return o[key] }
    return nil
  }

  public var isNull: Bool { if case .null = self { return true } else { return false } }
  public var stringValue: String? { if case .string(let s) = self { return s } else { return nil } }
  public var boolValue: Bool? { if case .bool(let b) = self { return b } else { return nil } }
  public var doubleValue: Double? { if case .number(let n) = self { return n } else { return nil } }
  public var intValue: Int? {
    if case .number(let n) = self, n.rounded() == n, abs(n) < 9.0e15 { return Int(n) }
    return nil
  }
  public var arrayValue: [JSON]? { if case .array(let a) = self { return a } else { return nil } }
  public var objectValue: [String: JSON]? { if case .object(let o) = self { return o } else { return nil } }

  /// JSON type name used in error messages.
  public var typeName: String {
    switch self {
    case .null: return "null"
    case .bool: return "boolean"
    case .number: return "number"
    case .string: return "string"
    case .array: return "array"
    case .object: return "object"
    }
  }

  /// Merges fields into a JSON object, skipping nil values.
  public func merging(_ other: [String: JSON?]) -> JSON {
    guard case .object(var o) = self else { return self }
    for (k, v) in other { if let v { o[k] = v } }
    return .object(o)
  }
}

// MARK: - Construction from Swift Values

extension JSON {
  /// Converts common Swift values to JSON. Maps nil to null and Date to ISO 8601 with offset.
  public static func from(_ value: Any?) -> JSON {
    guard let value else { return .null }
    let mirror = Mirror(reflecting: value)
    if mirror.displayStyle == .optional {
      if let child = mirror.children.first { return from(child.value) }
      return .null
    }
    switch value {
    case let j as JSON: return j
    case let s as String: return .string(s)
    case let s as Substring: return .string(String(s))
    case let b as Bool: return .bool(b)
    case let i as Int: return .number(Double(i))
    case let i as Int32: return .number(Double(i))
    case let i as Int64: return .number(Double(i))
    case let i as UInt: return .number(Double(i))
    case let d as Double: return d.isFinite ? .number(d) : .null
    case let f as Float: return f.isFinite ? .number(Double(f)) : .null
    case let d as Date: return .string(DateCodec.format(d))
    case let u as URL: return .string(u.isFileURL ? u.path : u.absoluteString)
    case let a as [Any?]: return .array(a.map { from($0) })
    case let a as [Any]: return .array(a.map { from($0) })
    case let o as [String: Any?]: return .object(o.mapValues { from($0) })
    case let o as [String: Any]: return .object(o.mapValues { from($0) })
    case let n as NSNumber:
      if CFGetTypeID(n) == CFBooleanGetTypeID() { return .bool(n.boolValue) }
      return .number(n.doubleValue)
    default: return .string(String(describing: value))
    }
  }

  /// Builds a JSON object, omitting fields whose values are nil or null.
  public static func obj(_ pairs: KeyValuePairs<String, Any?>) -> JSON {
    var o: [String: JSON] = [:]
    for (k, v) in pairs {
      guard let v else { continue }
      let j = from(v)
      if j.isNull { continue }
      o[k] = j
    }
    return .object(o)
  }
}

// MARK: - Encoding & Decoding

extension JSON {
  public static func parse(_ data: Data) throws -> JSON {
    let any = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    return fromFoundation(any)
  }

  public static func parse(_ string: String) throws -> JSON {
    try parse(Data(string.utf8))
  }

  static func fromFoundation(_ any: Any) -> JSON {
    switch any {
    case is NSNull: return .null
    case let n as NSNumber:
      if CFGetTypeID(n) == CFBooleanGetTypeID() { return .bool(n.boolValue) }
      return .number(n.doubleValue)
    case let s as String: return .string(s)
    case let a as [Any]: return .array(a.map(fromFoundation))
    case let o as [String: Any]: return .object(o.mapValues(fromFoundation))
    default: return .null
    }
  }

  var foundationValue: Any {
    switch self {
    case .null: return NSNull()
    case .bool(let b): return NSNumber(value: b)
    case .number(let n):
      if n.rounded() == n, abs(n) < 9.0e15 { return NSNumber(value: Int64(n)) }
      return NSNumber(value: n)
    case .string(let s): return s
    case .array(let a): return a.map { $0.foundationValue }
    case .object(let o): return o.mapValues { $0.foundationValue }
    }
  }

  public func data(pretty: Bool = false) -> Data {
    var opts: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed]
    if pretty { opts.insert(.prettyPrinted) }
    return (try? JSONSerialization.data(withJSONObject: foundationValue, options: opts)) ?? Data("null".utf8)
  }

  public func encoded(pretty: Bool = false) -> String {
    String(decoding: data(pretty: pretty), as: UTF8.self)
  }
}
