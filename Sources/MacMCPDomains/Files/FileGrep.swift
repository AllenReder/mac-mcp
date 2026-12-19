import Foundation
import MacMCPCore

extension FileBrowser {
  func grep() throws -> ToolResult {
    let query = try args.requiredString("query")
    guard !query.utf8.contains(10), !query.utf8.contains(13) else { throw ToolError.invalid("Use a single-line query") }
    let context = try args.int("context") ?? 0
    var remainingBytes = 16 * 1024 * 1024
    var matches: [JSON] = []
    try walk { folder, entry, _ in
      guard acceptsFile(entry), entry.info.st_size > 0 else { return true }
      guard remainingBytes > 0, matches.count < 500 else {
        partial = true
        return false
      }
      guard let file = try? access.openChild(entry, in: folder) else {
        partial = true
        return true
      }
      let count = min(Int(entry.info.st_size), remainingBytes, 2 * 1024 * 1024)
      remainingBytes -= count
      if count < entry.info.st_size { partial = true }
      do {
        let hits = try scan(file, count: count, query: query, context: context, maxHits: 500 - matches.count)
        try file.checkVersion()
        matches.append(contentsOf: hits)
      } catch is CancellationError {
        throw CancellationError()
      } catch let error as ToolError where error.code == .unsupported {
        // Binary and non-UTF-8 files are not text search candidates.
      } catch { partial = true }
      return true
    }
    return page(matches) { $0 }
  }

  /// Split on LF before decoding so a block boundary may fall inside a UTF-8 scalar.
  /// Delay each match until its trailing context is available.
  private func scan(_ file: OpenedItem, count: Int, query: String, context: Int, maxHits: Int) throws -> [JSON] {
    var hits: [JSON] = []
    var window: [(number: Int, text: String, match: Bool, clipped: Bool)] = []
    var lineNumber = 0
    func emit() {
      let i = window.count - context - 1
      guard i >= 0, window[i].match, hits.count < maxHits else { return }
      let row = window[i]
      hits.append(
        .obj([
          "path": file.entry.path, "line": row.number, "text": row.text, "truncated": row.clipped,
          "before": window[..<i].map(\.text), "after": window[(i + 1)...].filter { $0.number > 0 }.map(\.text),
        ]))
    }

    var pending: [UInt8] = []
    var oversized = false
    func finishLine() throws {
      lineNumber += 1
      if pending.last == 13 { pending.removeLast() }
      guard let text = String(bytes: pending, encoding: .utf8) else { throw ToolError.unsupported("Non-text content") }
      let match = text.range(of: query, options: .literal)
      let clipped = oversized || pending.count > 1024
      var snippet = text
      if clipped && !oversized {
        // Include the match even when it occurs late in a long line.
        let position = match.map { text.utf8.distance(from: text.startIndex, to: $0.lowerBound) } ?? 0
        var start = max(0, position - 128)
        var end = min(pending.count, start + 1024)
        while start > 0 && pending[start] & 0xc0 == 0x80 { start -= 1 }
        while end < pending.count && pending[end] & 0xc0 == 0x80 { end -= 1 }
        snippet = String(decoding: pending[start..<end], as: UTF8.self)
      }
      window.append((lineNumber, snippet, match != nil, clipped))
      if window.count > 2 * context + 1 { window.removeFirst() }
      emit()
      pending.removeAll(keepingCapacity: true)
      oversized = false
    }
    var position = 0
    while position < count {
      let chunk = try FileText.bytes(file, at: position, count: min(FileText.pageBytes, count - position))
      if chunk.isEmpty { break }
      position += chunk.count
      var start = 0
      for i in 0...chunk.count where i == chunk.count || chunk[i] == 10 {
        if !oversized {
          if pending.count + i - start > FileText.pageBytes {
            pending.removeAll()
            oversized = true
            partial = true
          } else {
            pending.append(contentsOf: chunk[start..<i])
          }
        }
        if i < chunk.count {
          if lineNumber.isMultiple(of: 256) { try Task.checkCancellation() }
          try finishLine()
          if hits.count >= maxHits {
            partial = true
            return hits
          }
        }
        start = i + 1
      }
    }
    if position == file.entry.info.st_size && (!pending.isEmpty || oversized) { try finishLine() }
    for _ in 0..<context {
      window.append((0, "", false, false))
      if window.count > 2 * context + 1 { window.removeFirst() }
      emit()
    }
    return hits
  }
}
