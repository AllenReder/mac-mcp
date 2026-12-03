import Foundation

/// Validated tool arguments. Accessors throw INVALID_ARGUMENT on type mismatch.
public struct Args: Sendable {
  public let raw: [String: JSON]

  public init(_ raw: [String: JSON]) { self.raw = raw }

  /// Returns true if the field is present and non-null.
  public func has(_ key: String) -> Bool {
    if let v = raw[key], !v.isNull { return true }
    return false
  }

  /// Returns true if the field is present (including null), distinguishing "keep unchanged" from "clear".
  public func isPresent(_ key: String) -> Bool { raw[key] != nil }

  /// Returns true if the field is explicitly null, indicating a clear operation.
  public func isNull(_ key: String) -> Bool { raw[key]?.isNull == true }

  public subscript(key: String) -> JSON? { raw[key] }

  public func string(_ key: String) throws -> String? {
    guard let v = raw[key], !v.isNull else { return nil }
    guard let s = v.stringValue else { throw ToolError.invalid("\(key) must be a string") }
    return s
  }

  public func requiredString(_ key: String) throws -> String {
    guard let s = try string(key), !s.isEmpty else { throw ToolError.invalid("Missing \(key)") }
    return s
  }

  public func int(_ key: String) throws -> Int? {
    guard let v = raw[key], !v.isNull else { return nil }
    guard let i = v.intValue else { throw ToolError.invalid("\(key) must be an integer") }
    return i
  }

  public func double(_ key: String) throws -> Double? {
    guard let v = raw[key], !v.isNull else { return nil }
    guard let d = v.doubleValue else { throw ToolError.invalid("\(key) must be a number") }
    return d
  }

  public func bool(_ key: String) throws -> Bool? {
    guard let v = raw[key], !v.isNull else { return nil }
    guard let b = v.boolValue else { throw ToolError.invalid("\(key) must be a boolean") }
    return b
  }

  public func stringArray(_ key: String) throws -> [String]? {
    guard let v = raw[key], !v.isNull else { return nil }
    guard let a = v.arrayValue else { throw ToolError.invalid("\(key) must be an array") }
    return try a.map {
      guard let s = $0.stringValue else { throw ToolError.invalid("Elements of \(key) must be strings") }
      return s
    }
  }

  public func array(_ key: String) throws -> [JSON]? {
    guard let v = raw[key], !v.isNull else { return nil }
    guard let a = v.arrayValue else { throw ToolError.invalid("\(key) must be an array") }
    return a
  }

  public func object(_ key: String) throws -> [String: JSON]? {
    guard let v = raw[key], !v.isNull else { return nil }
    guard let o = v.objectValue else { throw ToolError.invalid("\(key) must be an object") }
    return o
  }

  public func date(_ key: String) throws -> DateValue? {
    guard let s = try string(key) else { return nil }
    guard let d = DateCodec.parse(s) else { throw ToolError.invalid("\(key) is not a valid ISO 8601 date: \(s)") }
    return d
  }

  public func range(_ key: String) throws -> (start: DateValue?, end: DateValue?)? {
    guard let o = try object(key) else { return nil }
    let extra = o.keys.filter { $0 != "start" && $0 != "end" }.sorted()
    if !extra.isEmpty { throw ToolError.invalid("\(key) has unknown fields: \(extra.joined(separator: ", "))") }
    func part(_ k: String) throws -> DateValue? {
      guard let v = o[k], !v.isNull else { return nil }
      guard let s = v.stringValue, let d = DateCodec.parse(s) else {
        throw ToolError.invalid("\(key).\(k) is not a valid ISO 8601 date")
      }
      return d
    }
    return (try part("start"), try part("end"))
  }

  /// Parses an array of IDs, enforcing non-emptiness and a maximum count.
  public func ids(_ key: String = "ids", max: Int = 100) throws -> [String] {
    guard let a = try stringArray(key), !a.isEmpty else { throw ToolError.invalid("\(key) must not be empty") }
    if a.count > max { throw ToolError.invalid("\(key) accepts at most \(max) items at a time") }
    return a
  }

  /// Parses pagination parameters.
  public func page(defaultLimit: Int = 50, maxLimit: Int = 200) throws -> (limit: Int, offset: Int) {
    let limit = try int("limit") ?? defaultLimit
    if limit < 1 || limit > maxLimit { throw ToolError.invalid("limit must be between 1 and \(maxLimit)") }
    var offset = 0
    if let c = try string("cursor") {
      guard let o = Pagination.decode(c) else { throw ToolError.invalid("Invalid cursor") }
      offset = o
    }
    return (limit, offset)
  }
}

/// Offset-based pagination cursor.
public enum Pagination {
  public static func encode(_ offset: Int) -> String {
    Data("o:\(offset)".utf8).base64EncodedString()
  }

  public static func decode(_ cursor: String) -> Int? {
    guard let d = Data(base64Encoded: cursor), let s = String(data: d, encoding: .utf8), s.hasPrefix("o:") else {
      return nil
    }
    guard let o = Int(s.dropFirst(2)), o >= 0 else { return nil }
    return o
  }

  /// Returns a single page of items along with the next-page cursor.
  public static func slice<T>(_ items: [T], limit: Int, offset: Int) -> (page: [T], next: String?) {
    guard offset >= 0, offset < items.count else { return ([], nil) }
    let end = min(items.count, offset + limit)
    return (Array(items[offset..<end]), end < items.count ? encode(end) : nil)
  }
}
