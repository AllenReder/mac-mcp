import Darwin
import Foundation
import MacMCPCore

/// A single replacement hunk, retaining context and line terminators. Only the
/// displayed diff is clipped. Publication always uses the original UTF-8 bytes.
struct FileEdit {
  static let maxBytes = 1024 * 1024
  let original: OpenedItem?
  let bytes: Data
  let diff: String
  let truncated: Bool

  init(action: String, target: FileTarget, args: Args, access: FileAccess) throws {
    let before: Data
    if action == "create" {
      try target.requireMissing()
      original = nil
      before = Data()
    } else {
      let entry = try target.required(args.requiredString("if_version"))
      guard !entry.directory, entry.info.st_size <= Self.maxBytes else {
        throw ToolError.unsupported("Only UTF-8 files up to 1 MiB can be edited")
      }
      let file = try access.openChild(entry, in: target.parent)
      before = Data(try FileText.bytes(file, at: 0, count: Int(entry.info.st_size) + 1))
      guard before.count == entry.info.st_size else { throw FileTarget.changed }
      guard String(data: before, encoding: .utf8) != nil else { throw ToolError.unsupported("Expected UTF-8 text") }
      try file.checkVersion()
      original = file
    }
    var after = before
    switch action {
    case "edit":
      let needle = Data(try args.requiredString("old_text").utf8)
      guard let match = before.range(of: needle),
        before.range(of: needle, in: (match.lowerBound + 1)..<before.endIndex) == nil
      else {
        throw ToolError(.conflict, "old_text must match exactly once. Include more surrounding text.")
      }
      after.replaceSubrange(match, with: (try args.string("new_text") ?? "").utf8)
    case "append": after.append(contentsOf: try args.requiredString("content").utf8)
    case "create", "write": after = Data((try args.string("content") ?? "").utf8)
    default: throw ToolError.invalid("Unsupported edit")
    }
    guard after.count <= Self.maxBytes, !after.contains(0) else {
      throw ToolError.invalid("Result must be UTF-8 text without NUL bytes, at most 1 MiB")
    }
    bytes = after
    (diff, truncated) = Self.unified(before, after, name: target.name, create: action == "create")
  }

  func commit(to target: FileTarget, access: FileAccess) throws {
    try target.stageFile(access, original: original) { fd in
      try bytes.withUnsafeBytes { raw in
        var position = 0
        while position < raw.count {
          try Task.checkCancellation()
          let written = Darwin.write(fd, raw.baseAddress!.advanced(by: position), raw.count - position)
          if written < 0 && errno == EINTR { continue }
          guard written > 0 else { throw FileTarget.error("Write") }
          position += written
        }
      }
    }
  }

  private static func unified(_ a: Data, _ b: Data, name: String, create: Bool) -> (String, Bool) {
    if a == b && !create { return ("", false) }
    func lines(_ data: Data) -> [Range<Int>] {
      var spans: [Range<Int>] = []
      var start = 0
      for i in data.indices where data[i] == 10 {
        spans.append(start..<(i + 1))
        start = i + 1
      }
      if start < data.count { spans.append(start..<data.count) }
      return spans
    }
    let old = lines(a)
    let new = lines(b)
    var prefix = 0
    var suffix = 0
    let count = min(old.count, new.count)
    while prefix < count && a[old[prefix]] == b[new[prefix]] { prefix += 1 }
    while suffix < count - prefix && a[old[old.count - suffix - 1]] == b[new[new.count - suffix - 1]] { suffix += 1 }
    let start = max(0, prefix - 3)
    let end = old.count - max(0, suffix - 3)
    let oldCount = end - start
    let newCount = oldCount + new.count - old.count
    let safeName = name.replacingOccurrences(of: "\n", with: "\\n").replacingOccurrences(of: "\r", with: "\\r")
    var output = "--- \(create ? "/dev/null" : "a/" + safeName)\n+++ b/\(safeName)\n"
    output += "@@ -\(oldCount > 0 ? start + 1 : 0),\(oldCount) +\(newCount > 0 ? start + 1 : 0),\(newCount) @@\n"
    var clipped = false
    func append(_ marker: String, _ data: Data, _ ranges: ArraySlice<Range<Int>>) {
      for range in ranges {
        let room = 16384 - output.utf8.count
        if clipped || room <= 32 {
          clipped = true
          break
        }
        output += marker + String(decoding: data[range].prefix(room - 32), as: UTF8.self)
        if range.count > room - 32 {
          clipped = true
          break
        }
        if data[range.upperBound - 1] != 10 { output += "\n\\ No newline at end of file\n" }
      }
    }
    append(" ", a, old[start..<prefix])
    append("-", a, old[prefix..<(old.count - suffix)])
    append("+", b, new[prefix..<(new.count - suffix)])
    append(" ", a, old[(old.count - suffix)..<end])
    return (output, clipped)
  }
}
