import Foundation
import MacMCPCore
import SQLite3

/// Read-only SQLite reader shared by Messages (chat.db) and Mail (Envelope Index).
///
/// Opens strictly with `mode=ro` (no writes or schema creation). Reads uncommitted WAL data as well.
final class SQLiteReader {
  enum Value: Equatable, Sendable {
    case null
    case int(Int64)
    case double(Double)
    case text(String)
    case blob(Data)

    var int: Int64? {
      switch self {
      case .int(let i): return i
      case .double(let d): return Int64(d)
      case .text(let s): return Int64(s)
      default: return nil
      }
    }
    var double: Double? {
      switch self {
      case .int(let i): return Double(i)
      case .double(let d): return d
      default: return nil
      }
    }
    var string: String? {
      switch self {
      case .text(let s): return s
      case .int(let i): return String(i)
      case .blob(let d): return String(data: d, encoding: .utf8)
      default: return nil
      }
    }
    var data: Data? {
      switch self {
      case .blob(let d): return d
      case .text(let s): return Data(s.utf8)
      default: return nil
      }
    }
    var isNull: Bool { self == .null }
  }

  typealias Row = [String: Value]

  private let handle: OpaquePointer
  let path: String

  private init(handle: OpaquePointer, path: String) {
    self.handle = handle
    self.path = path
  }

  deinit { sqlite3_close_v2(handle) }

  /// Opens a database read-only. Throws NOT_FOUND if missing, or PERMISSION_DENIED without Full Disk Access.
  static func open(_ path: String) throws -> SQLiteReader {
    guard FileManager.default.fileExists(atPath: path) else { throw ToolError.notFound("database \(path)") }
    // Probe with open(2) first to distinguish permission errors from non-database files.
    let fd = Darwin.open(path, O_RDONLY)
    if fd < 0 {
      let e = errno
      if e == EPERM || e == EACCES {
        throw ToolError(
          .permissionDenied, "No permission to read \(path) (Full Disk Access required)",
          fix: "Allow mac-mcp in System Settings > Privacy & Security > Full Disk Access")
      }
      throw ToolError.app("Failed to open \(path): errno \(e)")
    }
    Darwin.close(fd)
    var uri = URLComponents()
    uri.scheme = "file"
    uri.path = path
    uri.queryItems = [URLQueryItem(name: "mode", value: "ro")]
    var db: OpaquePointer?
    let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX
    let rc = sqlite3_open_v2(uri.string ?? path, &db, flags, nil)
    guard rc == SQLITE_OK, let db else {
      let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "code \(rc)"
      if let db { sqlite3_close_v2(db) }
      throw ToolError.app("Failed to open database \(path): \(msg)")
    }
    sqlite3_busy_timeout(db, 2000)
    return SQLiteReader(handle: db, path: path)
  }

  /// Executes a read-only SQL query.
  func query(_ sql: String, _ binds: [Value] = []) throws -> [Row] {
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
      throw ToolError.app("SQL prepare failed: \(String(cString: sqlite3_errmsg(handle)))")
    }
    defer { sqlite3_finalize(stmt) }
    guard sqlite3_stmt_readonly(stmt) != 0 else { throw ToolError.app("Refused to execute non-read-only statement") }
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    for (i, v) in binds.enumerated() {
      let idx = Int32(i + 1)
      switch v {
      case .null: sqlite3_bind_null(stmt, idx)
      case .int(let n): sqlite3_bind_int64(stmt, idx, n)
      case .double(let d): sqlite3_bind_double(stmt, idx, d)
      case .text(let s): sqlite3_bind_text(stmt, idx, s, -1, transient)
      case .blob(let d):
        _ = d.withUnsafeBytes { sqlite3_bind_blob(stmt, idx, $0.baseAddress, Int32(d.count), transient) }
      }
    }
    var rows: [Row] = []
    let n = sqlite3_column_count(stmt)
    let names = (0..<n).map { String(cString: sqlite3_column_name(stmt, $0)) }
    while true {
      let rc = sqlite3_step(stmt)
      if rc == SQLITE_DONE { break }
      guard rc == SQLITE_ROW else { throw ToolError.app("SQL execution failed: \(String(cString: sqlite3_errmsg(handle)))") }
      var row: Row = [:]
      for i in 0..<n {
        let v: Value
        switch sqlite3_column_type(stmt, i) {
        case SQLITE_INTEGER: v = .int(sqlite3_column_int64(stmt, i))
        case SQLITE_FLOAT: v = .double(sqlite3_column_double(stmt, i))
        case SQLITE_TEXT: v = .text(String(cString: sqlite3_column_text(stmt, i)))
        case SQLITE_BLOB:
          let len = Int(sqlite3_column_bytes(stmt, i))
          if let p = sqlite3_column_blob(stmt, i), len > 0 { v = .blob(Data(bytes: p, count: len)) } else { v = .blob(Data()) }
        default: v = .null
        }
        row[names[Int(i)]] = v
      }
      rows.append(row)
    }
    return rows
  }

  /// Returns all table names and their column sets.
  func schema() throws -> [String: Set<String>] {
    var out: [String: Set<String>] = [:]
    for t in try query("SELECT name FROM sqlite_master WHERE type = 'table'") {
      guard let name = t["name"]?.string else { continue }
      let cols = try query("SELECT name FROM pragma_table_info(?)", [.text(name)]).compactMap { $0["name"]?.string }
      out[name] = Set(cols)
    }
    return out
  }

  /// Lists missing "table" or "table.column" entries from a schema.
  static func missing(_ required: [String: [String]], in schema: [String: Set<String>]) -> [String] {
    var out: [String] = []
    for (table, cols) in required.sorted(by: { $0.key < $1.key }) {
      guard let have = schema[table] else {
        out.append(table)
        continue
      }
      for c in cols where !have.contains(c) { out.append("\(table).\(c)") }
    }
    return out
  }

  /// Builds a SQL LIKE substring pattern for use with `ESCAPE '\'`.
  static func likeContains(_ s: String) -> String {
    var r = "%"
    for ch in s {
      if ch == "%" || ch == "_" || ch == "\\" { r.append("\\") }
      r.append(ch)
    }
    return r + "%"
  }
}
