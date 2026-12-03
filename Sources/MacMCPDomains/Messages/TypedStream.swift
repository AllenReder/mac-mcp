import Foundation

/// Decoder for NSArchiver's typedstream format, used by chat.db's `message.attributedBody` (NSAttributedString).
///
/// Parses data without instantiating any Objective-C classes, throwing on unrecognized input rather than crashing.
/// Format overview:
/// - Header: version integer (4), signature string "streamtyped", system version integer.
/// - Integers: signed single byte; 0x81 followed by int16, 0x82 followed by int32, 0x83 followed by float (4 or 8 bytes).
/// - 0x84 starts a new object or string, 0x85 denotes nil, 0x86 ends an object's contents.
///   Other bytes are table references: read as signed int + 110 (e.g. 0x92 -> 0).
/// - Two tables: shared string table (type encodings, class names, C string payloads) and object table (objects, classes, C string values).
///   A new object reserves its object-table slot before reading its class chain.
/// - Object contents: repeated groups of (type-encoding string + encoded values) until 0x86.
enum TypedStream {
  struct DecodeError: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
  }

  /// A class entry in the object table.
  final class ClassInfo {
    let name: String
    let version: Int64
    let superclass: ClassInfo?
    init(name: String, version: Int64, superclass: ClassInfo?) {
      self.name = name
      self.version = version
      self.superclass = superclass
    }
    var chain: [String] {
      var out: [String] = []
      var c: ClassInfo? = self
      while let x = c {
        out.append(x.name)
        c = x.superclass
      }
      return out
    }
  }

  /// A decoded object with its class and ordered field values. Repeated references return the same instance.
  final class Object {
    var cls: ClassInfo?
    var values: [Value] = []
    var className: String { cls?.name ?? "?" }
    func isKind(of name: String) -> Bool { cls?.chain.contains(name) ?? false }
  }

  indirect enum Value {
    case int(Int64)
    case double(Double)
    /// `+` type: raw bytes (used by NSString, etc.).
    case bytes(Data)
    /// `*` type: C string.
    case cstring(String?)
    case object(Object?)
    case cls(ClassInfo?)
    case selector(String?)
    case array([Value])
    case structure([Value])
  }

  fileprivate enum Entry {
    case object(Object)
    case cls(ClassInfo)
    case cstring(String?)
    case placeholder
  }

  struct Reader {
    let data: [UInt8]
    var pos = 0
    var strings: [Data] = []
    fileprivate var objects: [Entry] = []
    var depth = 0

    static let start: UInt8 = 0x84
    static let empty: UInt8 = 0x85
    static let end: UInt8 = 0x86
    static let refBase: Int64 = 110

    init(_ data: Data) { self.data = [UInt8](data) }

    mutating func byte() throws -> UInt8 {
      guard pos < data.count else { throw DecodeError(message: "Unexpected end of data at offset \(pos)") }
      defer { pos += 1 }
      return data[pos]
    }

    func peek() throws -> UInt8 {
      guard pos < data.count else { throw DecodeError(message: "Unexpected end of data at offset \(pos)") }
      return data[pos]
    }

    mutating func raw(_ n: Int) throws -> [UInt8] {
      guard n >= 0, pos + n <= data.count else { throw DecodeError(message: "Needed \(n) bytes at offset \(pos), but not enough data remained") }
      defer { pos += n }
      return Array(data[pos..<(pos + n)])
    }

    mutating func littleEndian(_ n: Int) throws -> UInt64 {
      let b = try raw(n)
      var v: UInt64 = 0
      for (i, x) in b.enumerated() { v |= UInt64(x) << (8 * UInt64(i)) }
      return v
    }

    /// Reads a signed integer given its already-consumed first byte.
    mutating func integer(first: UInt8) throws -> Int64 {
      switch first {
      case 0x81: return Int64(Int16(bitPattern: UInt16(try littleEndian(2))))
      case 0x82: return Int64(Int32(bitPattern: UInt32(try littleEndian(4))))
      case 0x83: throw DecodeError(message: "Expected integer at offset \(pos - 1), found float")
      default: return Int64(Int8(bitPattern: first))
      }
    }

    mutating func integer() throws -> Int64 { try integer(first: try byte()) }

    mutating func unsigned(bits: Int) throws -> Int64 {
      let first = try byte()
      // Interpret single byte as unsigned; truncate tagged values to the target bit width
      guard (0x81...0x83).contains(first) else { return Int64(first) }
      let v = try integer(first: first)
      switch bits {
      case 8: return Int64(UInt8(truncatingIfNeeded: v))
      case 16: return Int64(UInt16(truncatingIfNeeded: v))
      case 32: return Int64(UInt32(truncatingIfNeeded: v))
      default: return v
      }
    }

    mutating func float(double: Bool) throws -> Double {
      let first = try byte()
      if first == 0x83 {
        if double { return Double(bitPattern: try littleEndian(8)) }
        return Double(Float(bitPattern: UInt32(try littleEndian(4))))
      }
      return Double(try integer(first: first))
    }

    /// Reads a table reference index given its already-consumed first byte.
    mutating func reference(first: UInt8) throws -> Int {
      let v = try integer(first: first) + Self.refBase
      guard v >= 0 else { throw DecodeError(message: "Negative reference index at offset \(pos)") }
      return Int(v)
    }

    /// Reads a shared string (type encoding, class name, or C string payload).
    mutating func sharedString() throws -> Data? {
      let first = try byte()
      switch first {
      case Self.empty: return nil
      case Self.start:
        let n = try integer()
        guard n >= 0 else { throw DecodeError(message: "Negative string length") }
        let s = Data(try raw(Int(n)))
        strings.append(s)
        return s
      default:
        let i = try reference(first: first)
        guard i < strings.count else { throw DecodeError(message: "String reference \(i) out of range (count \(strings.count))") }
        return strings[i]
      }
    }

    mutating func header() throws {
      let version = try integer()
      // The header signature is a plain length-prefixed byte sequence, not entered in the shared string table
      let n = try integer()
      guard n == 11, String(decoding: try raw(11), as: UTF8.self) == "streamtyped" else {
        throw DecodeError(message: "Not typedstream data")
      }
      guard version == 4 else { throw DecodeError(message: "Unsupported typedstream version \(version)") }
      _ = try integer()  // system version
    }

    mutating func classInfo() throws -> ClassInfo? {
      let first = try byte()
      switch first {
      case Self.empty: return nil
      case Self.start:
        guard let nameData = try sharedString() else { throw DecodeError(message: "Empty class name") }
        let version = try integer()
        let slot = objects.count
        objects.append(.placeholder)
        let sup = try classInfo()
        let c = ClassInfo(name: String(decoding: nameData, as: UTF8.self), version: version, superclass: sup)
        objects[slot] = .cls(c)
        return c
      default:
        let i = try reference(first: first)
        guard i < objects.count, case .cls(let c) = objects[i] else {
          throw DecodeError(message: "Invalid class reference \(i)")
        }
        return c
      }
    }

    mutating func object() throws -> Object? {
      let first = try byte()
      switch first {
      case Self.empty: return nil
      case Self.start:
        depth += 1
        defer { depth -= 1 }
        guard depth < 64 else { throw DecodeError(message: "Object nesting too deep") }
        let obj = Object()
        objects.append(.object(obj))
        obj.cls = try classInfo()
        while try peek() != Self.end {
          obj.values.append(contentsOf: try group())
        }
        pos += 1
        return obj
      default:
        let i = try reference(first: first)
        guard i < objects.count, case .object(let o) = objects[i] else {
          throw DecodeError(message: "Invalid object reference \(i)")
        }
        return o
      }
    }

    mutating func cstringValue() throws -> String? {
      let first = try byte()
      switch first {
      case Self.empty: return nil
      case Self.start:
        let slot = objects.count
        objects.append(.placeholder)
        let s = try sharedString().map { String(decoding: $0, as: UTF8.self) }
        objects[slot] = .cstring(s)
        return s
      default:
        let i = try reference(first: first)
        guard i < objects.count, case .cstring(let s) = objects[i] else { throw DecodeError(message: "Invalid C string reference \(i)") }
        return s
      }
    }

    /// Reads a typed group: a type-encoding string followed by each encoded value.
    mutating func group() throws -> [Value] {
      guard let enc = try sharedString() else { throw DecodeError(message: "Empty type encoding") }
      var types = [UInt8](enc)[...]
      var out: [Value] = []
      while !types.isEmpty { out.append(try value(&types)) }
      return out
    }

    mutating func value(_ types: inout ArraySlice<UInt8>) throws -> Value {
      let t = types.removeFirst()
      switch t {
      case UInt8(ascii: "@"): return .object(try object())
      case UInt8(ascii: "#"): return .cls(try classInfo())
      case UInt8(ascii: "*"): return .cstring(try cstringValue())
      case UInt8(ascii: ":"): return .selector(try sharedString().map { String(decoding: $0, as: UTF8.self) })
      case UInt8(ascii: "+"):
        let n = try integer()
        guard n >= 0 else { throw DecodeError(message: "Negative byte length") }
        return .bytes(Data(try raw(Int(n))))
      case UInt8(ascii: "c"), UInt8(ascii: "s"), UInt8(ascii: "i"), UInt8(ascii: "l"), UInt8(ascii: "q"),
        UInt8(ascii: "B"):
        return .int(try integer())
      case UInt8(ascii: "C"): return .int(try unsigned(bits: 8))
      case UInt8(ascii: "S"): return .int(try unsigned(bits: 16))
      case UInt8(ascii: "I"), UInt8(ascii: "L"): return .int(try unsigned(bits: 32))
      case UInt8(ascii: "Q"): return .int(try unsigned(bits: 64))
      case UInt8(ascii: "f"): return .double(try float(double: false))
      case UInt8(ascii: "d"): return .double(try float(double: true))
      case UInt8(ascii: "["):
        var digits = ""
        while let c = types.first, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(c) {
          digits.append(Character(UnicodeScalar(c)))
          types.removeFirst()
        }
        guard let count = Int(digits) else { throw DecodeError(message: "Array type is missing length") }
        let elemStart = types.startIndex
        var bracket = 1
        var idx = elemStart
        while idx < types.endIndex {
          if types[idx] == UInt8(ascii: "[") { bracket += 1 }
          if types[idx] == UInt8(ascii: "]") {
            bracket -= 1
            if bracket == 0 { break }
          }
          idx += 1
        }
        guard idx < types.endIndex else { throw DecodeError(message: "Unterminated array type") }
        let elem = types[elemStart..<idx]
        types = types[(idx + 1)...]
        if elem.count == 1, let c = elem.first, c == UInt8(ascii: "c") || c == UInt8(ascii: "C") {
          return .bytes(Data(try raw(count)))
        }
        var items: [Value] = []
        for _ in 0..<count {
          var e = elem
          while !e.isEmpty { items.append(try value(&e)) }
        }
        return .array(items)
      case UInt8(ascii: "{"):
        // {name=types}
        var bracket = 1
        var idx = types.startIndex
        var eq: Int?
        while idx < types.endIndex {
          let c = types[idx]
          if c == UInt8(ascii: "=") && eq == nil && bracket == 1 { eq = idx }
          if c == UInt8(ascii: "{") { bracket += 1 }
          if c == UInt8(ascii: "}") {
            bracket -= 1
            if bracket == 0 { break }
          }
          idx += 1
        }
        guard idx < types.endIndex else { throw DecodeError(message: "Unterminated struct type") }
        var fields = types[((eq ?? (types.startIndex - 1)) + 1)..<idx]
        types = types[(idx + 1)...]
        var items: [Value] = []
        while !fields.isEmpty { items.append(try value(&fields)) }
        return .structure(items)
      default:
        throw DecodeError(message: "Unsupported type encoding '\(Character(UnicodeScalar(t)))' (offset \(pos))")
      }
    }
  }

  /// Decodes the entire stream and returns top-level values (typically a single object).
  static func decode(_ data: Data) throws -> [Value] {
    var r = Reader(data)
    try r.header()
    var out: [Value] = []
    while r.pos < r.data.count {
      out.append(contentsOf: try r.group())
    }
    return out
  }

  // MARK: - NSAttributedString

  /// Decoded rich text with plain string and attribute runs (ranges are in UTF-16 code units).
  struct AttributedString {
    var string: String
    var runs: [(range: NSRange, attributes: [String: Any])]

    /// Returns values for the given attribute key across all runs.
    func values(of key: String) -> [Any] { runs.compactMap { $0.attributes[key] } }
  }

  /// Converts decoded typedstream values into Swift/Foundation types (NSString -> String, NSNumber -> Int/Double, NSDictionary, NSArray, NSData).
  static func foundationValue(_ v: Value, depth: Int = 0) -> Any? {
    guard depth < 16 else { return nil }
    switch v {
    case .int(let i): return i
    case .double(let d): return d
    case .bytes(let b): return String(data: b, encoding: .utf8) ?? b
    case .cstring(let s): return s
    case .selector(let s): return s
    case .cls(let c): return c?.name
    case .array(let a), .structure(let a): return a.map { foundationValue($0, depth: depth + 1) as Any }
    case .object(let o):
      guard let o else { return nil }
      return foundationObject(o, depth: depth + 1)
    }
  }

  static func foundationObject(_ o: Object, depth: Int = 0) -> Any? {
    if o.isKind(of: "NSString") { return stringValue(o) }
    if o.isKind(of: "NSNumber") {
      // [cstring type encoding, value]
      guard o.values.count >= 2 else { return nil }
      return foundationValue(o.values[1], depth: depth)
    }
    if o.isKind(of: "NSDictionary") {
      guard case .int(let n)? = o.values.first else { return [String: Any]() }
      var d: [String: Any] = [:]
      var i = 1
      for _ in 0..<n {
        guard i + 1 < o.values.count else { break }
        let k = foundationValue(o.values[i], depth: depth)
        let v = foundationValue(o.values[i + 1], depth: depth)
        if let k { d[String(describing: k)] = v ?? NSNull() }
        i += 2
      }
      return d
    }
    if o.isKind(of: "NSArray") {
      guard case .int(let n)? = o.values.first else { return [Any]() }
      return o.values.dropFirst().prefix(Int(n)).map { foundationValue($0, depth: depth) ?? NSNull() }
    }
    if o.isKind(of: "NSData") {
      for v in o.values { if case .bytes(let b) = v { return b } }
      return Data()
    }
    if o.isKind(of: "NSAttributedString") { return (try? attributedString(o))?.string }
    if o.isKind(of: "NSURL") {
      for v in o.values { if case .object(let s?) = v, let str = stringValue(s) { return str } }
    }
    return nil
  }

  static func stringValue(_ o: Object) -> String? {
    for v in o.values {
      if case .bytes(let b) = v { return String(data: b, encoding: .utf8) ?? String(decoding: b, as: UTF8.self) }
    }
    return nil
  }

  /// Interprets a decoded NSAttributedString object into its text and attribute runs.
  ///
  /// Layout: backing NSString, followed by repeated (attribute-table index, run length) pairs;
  /// the first occurrence of each index is immediately followed by its attribute dictionary.
  static func attributedString(_ o: Object) throws -> AttributedString {
    guard o.isKind(of: "NSAttributedString") else {
      throw DecodeError(message: "Root object is \(o.className), not NSAttributedString")
    }
    guard case .object(let so?)? = o.values.first, let text = stringValue(so) else {
      throw DecodeError(message: "NSAttributedString is missing text")
    }
    var dicts: [Int64: [String: Any]] = [:]
    var runs: [(NSRange, [String: Any])] = []
    var location = 0
    var i = 1
    while i + 1 < o.values.count {
      guard case .int(let idx) = o.values[i], case .int(let len) = o.values[i + 1] else { break }
      i += 2
      if dicts[idx] == nil, i < o.values.count, case .object(let d) = o.values[i] {
        dicts[idx] = d.flatMap { foundationObject($0) as? [String: Any] } ?? [:]
        i += 1
      }
      runs.append((NSRange(location: location, length: Int(len)), dicts[idx] ?? [:]))
      location += Int(len)
    }
    return AttributedString(string: text, runs: runs)
  }

  /// Decodes an `attributedBody` blob into an `AttributedString`.
  static func decodeAttributedString(_ data: Data) throws -> AttributedString {
    let top = try decode(data)
    for v in top {
      if case .object(let o?) = v { return try attributedString(o) }
    }
    throw DecodeError(message: "No object found")
  }
}
