import Darwin
import Foundation
import MacMCPCore

enum FileText {
  static let pageBytes = 64 * 1024
  private static let invalidText = ToolError.unsupported("Expected UTF-8 text without NUL bytes")

  /// Read by descriptor with a fixed upper bound, including when a client supplies an offset.
  static func bytes(_ file: OpenedItem, at start: Int, count: Int) throws -> [UInt8] {
    try Task.checkCancellation()
    var buffer = [UInt8](repeating: 0, count: count)
    let n = buffer.withUnsafeMutableBytes { pread(file.fd, $0.baseAddress, count, off_t(start)) }
    guard n >= 0 else { throw ToolError.app("Unable to read file") }
    buffer.removeLast(count - n)
    guard !buffer.contains(0) else { throw invalidText }
    return buffer
  }

  private static func byteOffset(_ file: OpenedItem, line: Int) throws -> Int {
    var remaining = line - 1
    var position = 0
    while remaining > 0 && position < file.entry.info.st_size {
      guard position < 16 * 1024 * 1024 else {
        throw ToolError.invalid("Line offset exceeds the scan budget. Continue using next_cursor.")
      }
      let chunk = try bytes(file, at: position, count: pageBytes)
      if chunk.isEmpty { break }
      for i in chunk.indices where chunk[i] == 10 {
        remaining -= 1
        if remaining == 0 { return position + i + 1 }
      }
      position += chunk.count
    }
    if remaining > 0 { throw ToolError.invalid("Line offset exceeds file length") }
    return position
  }

  static func read(_ file: OpenedItem, args: Args) throws -> ToolResult {
    let entry = file.entry
    guard !entry.directory else { throw ToolError.invalid("Expected a regular text file") }
    let limit = try args.int("limit") ?? 200
    let line: Int
    let start: Int
    if let cursor = try args.string("cursor") {
      let fields = cursor.split(separator: ":")
      guard fields.count == 3, let p = Int(fields[1]), let l = Int(fields[2]),
        p >= 0, l > 0, l - 1 <= p
      else {
        throw ToolError.invalid("Invalid text cursor")
      }
      guard fields[0] == entry.version else { throw ToolError(.conflict, "File changed between pages") }
      guard p < entry.info.st_size else { throw ToolError.invalid("Invalid text cursor") }
      line = l
      start = p
    } else {
      line = try args.int("offset") ?? 1
      start = try byteOffset(file, line: line)
    }

    let chunk = try bytes(file, at: start, count: pageBytes + 1)
    var end = min(chunk.count, pageBytes)
    if end < chunk.count {
      // Retain a complete Unicode scalar and CRLF on the same page.
      while end > 0 && chunk[end] & 0xc0 == 0x80 { end -= 1 }
      if end > 0 && chunk[end - 1] == 13 && chunk[end] == 10 { end -= 1 }
    }
    var newlines = 0
    for i in 0..<end where chunk[i] == 10 {
      newlines += 1
      if newlines == limit {
        end = i + 1
        break
      }
    }
    guard end > 0 || chunk.isEmpty, let text = String(bytes: chunk.prefix(end), encoding: .utf8) else {
      throw invalidText
    }
    try file.checkVersion()
    let more = start + end < entry.info.st_size
    let next = more ? "\(entry.version):\(start + end):\(line + newlines)" : nil
    let total = line - 1 + newlines + (end > 0 && chunk[end - 1] != 10 ? 1 : 0)
    return ToolResult(
      JSON.obj([
        "path": entry.path, "version": entry.version, "offset": line, "text": text,
        "next_cursor": next, "truncated": more, "total_lines": more ? nil : total,
      ]))
  }
}
