import Foundation

/// User configuration loaded from ~/.config/mac-mcp/config.toml (override path with MAC_MCP_CONFIG).
///
/// ```toml
/// tools = ["default", "comms", "photos_read"]  # group names, tool names, or "all"
/// experimental = false                         # expose unverified actions
///
/// [policy]                                     # allow / confirm / deny
/// mail_send = "confirm"
/// "reminders_delete.list" = "deny"
///
/// [files]                                      # restrict attachment and import/export paths to these directories
/// roots = ["~"]
///
/// [filesystem]                                 # independent grants for the files group
/// enabled = false
/// read_roots = []
/// ```
public struct Config: Sendable, Equatable {
  public var tools: [String] = ["default"]
  public var experimental = false
  public var policy: [String: String] = [:]
  public var fileRoots: [String] = ["~"]
  /// Independent from attachment import/export. No implicit home directory.
  public var filesystem = FilesystemConfig()
  public private(set) var sourcePath = Config.path
  private var loadedFromDisk = false

  public init() {}

  public static var path: String {
    if let p = ProcessInfo.processInfo.environment["MAC_MCP_CONFIG"], !p.isEmpty { return p }
    return NSHomeDirectory() + "/.config/mac-mcp/config.toml"
  }

  public static func load(from path: String = Config.path) throws -> Config {
    guard FileManager.default.fileExists(atPath: path) else { return Config() }
    let text = try String(contentsOfFile: path, encoding: .utf8)
    var config = try parse(text)
    config.sourcePath = path
    config.loadedFromDisk = true
    return config
  }

  /// Check the actual file again, including edits made while awaiting an approval.
  public func checkFileGrants() throws {
    try Task.checkCancellation()
    if loadedFromDisk, (try? Self.load(from: sourcePath)) != self {
      throw ToolError(.permissionDenied, "Configuration changed. Check the current folder grants and retry.")
    }
  }

  public func fileChangePolicy(tool: String, action: String) -> String {
    let configured = policy["\(tool).\(action)"] ?? policy[tool] ?? "confirm"
    if tool == "files_delete" || action == "download" {
      return configured == "deny" ? "deny" : "confirm"
    }
    return configured
  }

  public static func parse(_ text: String) throws -> Config {
    let table = try TOML.parse(text)
    let allowedTopKeys: Set = ["tools", "experimental", "policy", "files", "filesystem"]
    if let unknown = table.keys.sorted().first(where: { !allowedTopKeys.contains($0) }) {
      throw ToolError.invalid("config.toml: unknown key \"\(unknown)\"")
    }
    var c = Config()
    if let raw = table["filesystem"] { c.filesystem = try FilesystemConfig(raw) }
    if let raw = table["tools"] {
      guard let t = raw.stringArray else {
        throw ToolError.invalid("config.toml: tools must be an array of strings, e.g. tools = [\"default\"]")
      }
      if t.contains(where: { $0.trimmingCharacters(in: .whitespaces).isEmpty }) {
        throw ToolError.invalid("config.toml: tools entries must be non-empty strings")
      }
      c.tools = t
    }
    if let raw = table["experimental"] {
      guard let e = raw.bool else {
        throw ToolError.invalid("config.toml: experimental must be a boolean")
      }
      c.experimental = e
    }
    if let raw = table["policy"] {
      guard case .table(let p) = raw else {
        throw ToolError.invalid("config.toml: policy must be a table")
      }
      for (k, v) in p {
        switch v {
        case .string(let s):
          guard ["allow", "confirm", "deny"].contains(s) else {
            throw ToolError.invalid("config.toml: policy.\(k) must be allow, confirm, or deny")
          }
          if c.policy[k] != nil { throw ToolError.invalid("config.toml: duplicate policy key \"\(k)\"") }
          c.policy[k] = s
        case .table(let sub):
          for (subK, subV) in sub {
            guard let s = subV.string, ["allow", "confirm", "deny"].contains(s) else {
              throw ToolError.invalid("config.toml: policy.\(k).\(subK) must be allow, confirm, or deny")
            }
            let full = "\(k).\(subK)"
            if c.policy[full] != nil { throw ToolError.invalid("config.toml: duplicate policy key \"\(full)\"") }
            c.policy[full] = s
          }
        default:
          throw ToolError.invalid("config.toml: policy.\(k) must be allow, confirm, or deny")
        }
      }
    }
    if let raw = table["files"] {
      guard case .table(let f) = raw else {
        throw ToolError.invalid("config.toml: files must be a table")
      }
      if let unknown = f.keys.sorted().first(where: { $0 != "roots" }) {
        throw ToolError.invalid("config.toml: unknown key \"files.\(unknown)\"")
      }
      if let rawRoots = f["roots"] {
        guard let r = rawRoots.stringArray else {
          throw ToolError.invalid("config.toml: files.roots must be an array of path strings")
        }
        if r.contains(where: { $0.trimmingCharacters(in: .whitespaces).isEmpty }) {
          throw ToolError.invalid("config.toml: files.roots entries must be non-empty paths")
        }
        c.fileRoots = r
      }
    }
    return c
  }

  /// Allowed file directories with ~ expanded.
  public var expandedFileRoots: [String] {
    fileRoots.map { ($0 as NSString).expandingTildeInPath }
  }
}

/// Minimal TOML subset for mac-mcp config: comments, [table], [table.subtable], and key = string / bool / number / string array (including multiline arrays).
public enum TOML {
  public indirect enum Value: Sendable, Equatable {
    case string(String)
    case bool(Bool)
    case number(Double)
    case array([Value])
    case table([String: Value])

    public var string: String? { if case .string(let s) = self { return s } else { return nil } }
    public var bool: Bool? { if case .bool(let b) = self { return b } else { return nil } }
    public var number: Double? { if case .number(let n) = self { return n } else { return nil } }
    public var stringArray: [String]? {
      guard case .array(let a) = self else { return nil }
      let s = a.compactMap { $0.string }
      return s.count == a.count ? s : nil
    }
  }

  public static func parse(_ text: String) throws -> [String: Value] {
    var root: [String: Value] = [:]
    var current: [String] = []
    let lines = text.components(separatedBy: .newlines)
    var i = 0
    while i < lines.count {
      let startLine = i
      let line = stripComment(lines[i]).trimmingCharacters(in: .whitespaces)
      i += 1
      if line.isEmpty { continue }
      if line.hasPrefix("[") {
        guard line.hasSuffix("]"), !line.hasPrefix("[[") else { throw err(startLine, "Unsupported table header") }
        current = try splitKey(String(line.dropFirst().dropLast()), line: startLine)
        try ensureTable(&root, current, line: startLine)
        continue
      }
      guard let eq = indexOfTopLevelEquals(line) else { throw err(startLine, "Missing =") }
      let keyPart = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
      var valuePart = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
      let key = try splitKey(keyPart, line: startLine)
      if valuePart.hasPrefix("[") {
        var depth = try bracketDelta(valuePart, line: startLine)
        while depth > 0 {
          guard i < lines.count else { throw err(startLine, "Unterminated array") }
          let cont = stripComment(lines[i]).trimmingCharacters(in: .whitespaces)
          i += 1
          if cont.isEmpty { continue }
          valuePart += " " + cont
          depth += try bracketDelta(cont, line: i - 1)
          if depth < 0 { throw err(i - 1, "Unexpected ]") }
        }
        if depth < 0 { throw err(startLine, "Unexpected ]") }
      }
      let value = try parseValue(valuePart, line: startLine)
      try set(&root, current + key, value, line: startLine)
    }
    return root
  }

  private static func err(_ line: Int, _ msg: String) -> ToolError {
    ToolError.invalid("config.toml line \(line + 1): \(msg)")
  }

  private static func stripComment(_ s: String) -> String {
    var inString = false
    var escaped = false
    var out = ""
    for ch in s {
      if inString {
        if escaped {
          escaped = false
        } else if ch == "\\" {
          escaped = true
        } else if ch == "\"" {
          inString = false
        }
      } else {
        if ch == "\"" { inString = true }
        else if ch == "#" { break }
      }
      out.append(ch)
    }
    return out
  }

  private static func bracketDelta(_ s: String, line: Int) throws -> Int {
    var inString = false
    var escaped = false
    var delta = 0
    for ch in s {
      if inString {
        if escaped { escaped = false }
        else if ch == "\\" { escaped = true }
        else if ch == "\"" { inString = false }
      } else {
        if ch == "\"" { inString = true }
        else if ch == "[" { delta += 1 }
        else if ch == "]" { delta -= 1 }
      }
    }
    if inString { throw err(line, "Unterminated string literal") }
    return delta
  }

  private static func indexOfTopLevelEquals(_ s: String) -> String.Index? {
    var inString = false
    var escaped = false
    var i = s.startIndex
    while i < s.endIndex {
      let ch = s[i]
      if inString {
        if escaped { escaped = false }
        else if ch == "\\" { escaped = true }
        else if ch == "\"" { inString = false }
      } else {
        if ch == "\"" { inString = true }
        else if ch == "=" { return i }
      }
      i = s.index(after: i)
    }
    return nil
  }

  private static func splitKey(_ s: String, line: Int) throws -> [String] {
    var parts: [String] = []
    var cur = ""
    var inString = false
    var escaped = false
    for ch in s {
      if inString {
        if escaped { cur.append(ch); escaped = false }
        else if ch == "\\" { escaped = true }
        else if ch == "\"" { inString = false }
        else { cur.append(ch) }
        continue
      }
      if ch == "\"" { inString = true; continue }
      if ch == "." { parts.append(cur.trimmingCharacters(in: .whitespaces)); cur = ""; continue }
      cur.append(ch)
    }
    if inString { throw err(line, "Unterminated quoted key") }
    parts.append(cur.trimmingCharacters(in: .whitespaces))
    if parts.contains(where: { $0.isEmpty }) { throw err(line, "Empty key name") }
    return parts
  }

  private static func parseValue(_ s: String, line: Int) throws -> Value {
    if s.hasPrefix("\"") {
      guard s.count >= 2, s.hasSuffix("\"") else { throw err(line, "Unterminated string literal") }
      let inner = String(s.dropFirst().dropLast())
      return .string(try unescape(inner, line: line))
    }
    if s == "true" { return .bool(true) }
    if s == "false" { return .bool(false) }
    if s.hasPrefix("[") {
      guard s.hasSuffix("]") else { throw err(line, "Unterminated array") }
      let inner = String(s.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
      if inner.isEmpty { return .array([]) }
      var rawItems: [String] = []
      var cur = ""
      var inString = false
      var escaped = false
      var depth = 0
      for ch in inner {
        if inString {
          if escaped { escaped = false }
          else if ch == "\\" { escaped = true }
          else if ch == "\"" { inString = false }
          cur.append(ch)
          continue
        }
        if ch == "\"" { inString = true; cur.append(ch); continue }
        if ch == "[" { depth += 1; cur.append(ch); continue }
        if ch == "]" { depth -= 1; cur.append(ch); continue }
        if ch == "," && depth == 0 {
          rawItems.append(cur.trimmingCharacters(in: .whitespaces))
          cur = ""
          continue
        }
        cur.append(ch)
      }
      if inString { throw err(line, "Unterminated string literal") }
      let tail = cur.trimmingCharacters(in: .whitespaces)
      if !tail.isEmpty { rawItems.append(tail) }
      if rawItems.isEmpty || rawItems.contains(where: { $0.isEmpty }) {
        throw err(line, "Empty array element")
      }
      return .array(try rawItems.map { try parseValue($0, line: line) })
    }
    if let d = Double(s.replacingOccurrences(of: "_", with: "")), d.isFinite { return .number(d) }
    throw err(line, "Unparseable value: \(s)")
  }

  private static func unescape(_ s: String, line: Int) throws -> String {
    var out = ""
    var i = s.startIndex
    while i < s.endIndex {
      let ch = s[i]
      if ch == "\\" {
        let next = s.index(after: i)
        guard next < s.endIndex else { throw err(line, "Trailing backslash in string") }
        switch s[next] {
        case "\"": out.append("\"")
        case "\\": out.append("\\")
        case "n": out.append("\n")
        case "t": out.append("\t")
        case "r": out.append("\r")
        default: throw err(line, "Unsupported escape sequence: \\\(s[next])")
        }
        i = s.index(after: next)
      } else {
        if ch == "\"" { throw err(line, "Unescaped quote in string") }
        out.append(ch)
        i = s.index(after: i)
      }
    }
    return out
  }

  private static func ensureTable(_ root: inout [String: Value], _ path: [String], line: Int) throws {
    guard let first = path.first else { return }
    var sub: [String: Value]
    switch root[first] {
    case .table(let t)?: sub = t
    case nil: sub = [:]
    default: throw err(line, "\(first) is already a value and cannot be used as a table")
    }
    try ensureTable(&sub, Array(path.dropFirst()), line: line)
    root[first] = .table(sub)
  }

  private static func set(_ root: inout [String: Value], _ path: [String], _ value: Value, line: Int) throws {
    guard let first = path.first else { return }
    if path.count == 1 {
      if root[first] != nil { throw err(line, "Duplicate key: \(first)") }
      root[first] = value
      return
    }
    var sub: [String: Value]
    switch root[first] {
    case .table(let t)?: sub = t
    case nil: sub = [:]
    default: throw err(line, "\(first) is already a value and cannot be used as a table")
    }
    try set(&sub, Array(path.dropFirst()), value, line: line)
    root[first] = .table(sub)
  }
}
