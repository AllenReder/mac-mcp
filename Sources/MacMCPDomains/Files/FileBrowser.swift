import Darwin
import Foundation
import MacMCPCore

/// Short-lived traversal state. All roots share a budget, including skipped entries.
final class FileBrowser {
  let args: Args
  let access: FileAccess
  let scopes: [String]
  private let selectedFolder: OpenedItem?
  let extensions: Set<String>
  private let limit: Int
  private let offset: Int
  private var remaining = 10_000
  var partial = false

  init(_ args: Args, _ config: Config) throws {
    self.args = args
    access = try FileAccess(config)
    (limit, offset) = try args.page(defaultLimit: 100, maxLimit: 500)
    if let path = try args.string("path") {
      let folder = try access.openPath(path)
      guard folder.entry.directory else { throw ToolError.invalid("Expected a directory") }
      selectedFolder = folder
      scopes = [folder.entry.path]
    } else {
      selectedFolder = nil
      scopes = access.roots
    }
    let values = try args.stringArray("extensions") ?? []
    guard values.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 255 && !$0.contains("/") && !$0.hasPrefix(".") }) else {
      throw ToolError.invalid("Use file extensions without a leading dot")
    }
    extensions = Set(values.map { $0.lowercased() })
  }

  func acceptsFile(_ entry: FileEntry) -> Bool {
    !entry.directory && (extensions.isEmpty || extensions.contains((entry.name as NSString).pathExtension.lowercased()))
  }

  /// Filter before sorting or paginating, so excluded names never appear in results.
  private func children(_ folder: OpenedItem) throws -> [FileEntry] {
    let copy = dup(folder.fd)
    guard copy >= 0 else { throw ToolError.app("Cannot open directory stream") }
    guard let stream = fdopendir(copy) else {
      close(copy)
      throw FileAccess.denied
    }
    defer { closedir(stream) }
    var entries: [FileEntry] = []
    while remaining > 0 {
      try Task.checkCancellation()
      errno = 0
      guard let raw = readdir(stream) else {
        if errno != 0 { partial = true }
        break
      }
      let name = withUnsafeBytes(of: raw.pointee.d_name) {
        String(bytes: $0.prefix(Int(raw.pointee.d_namlen)), encoding: .utf8)
      }
      guard let name, name != ".", name != ".." else { continue }
      remaining -= 1
      if let child = try? access.child(name, in: folder, metadataOnly: true) { entries.append(child) }
    }
    if remaining == 0 { partial = true }
    return entries.sorted { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }
  }

  /// Return false from visit to stop the entire walk. The caller may open a child relative to its parent.
  func walk(depth: Int = 32, visit: (OpenedItem, FileEntry, Int) throws -> Bool) throws {
    func descend(_ folder: OpenedItem, _ level: Int) throws -> Bool {
      for entry in try children(folder) {
        try Task.checkCancellation()
        if try !visit(folder, entry, level) { return false }
        guard entry.directory, entry.local, remaining > 0 else { continue }
        if level == depth {
          if depth == 32 { partial = true }
          continue
        }
        guard let sub = try? access.openChild(entry, in: folder) else {
          partial = true
          continue
        }
        if try !descend(sub, level + 1) { return false }
      }
      return true
    }
    if let selectedFolder {
      _ = try descend(selectedFolder, 1)
      return
    }
    for path in scopes {
      let folder: OpenedItem
      do { folder = try access.openPath(path) } catch {
        if scopes.count == 1 { throw error }
        partial = true
        continue
      }
      if try !descend(folder, 1) { return }
    }
  }

  func page<T>(_ rows: [T], render: (T) -> JSON) -> ToolResult {
    var items: [JSON] = []
    var budget = 128 * 1024
    for row in rows.dropFirst(offset).prefix(limit) {
      let item = render(row)
      budget -= item.data().count
      if budget < 0 && !items.isEmpty { break }
      items.append(item)
    }
    let next = offset < rows.count && items.count < rows.count - offset ? Pagination.encode(offset + items.count) : nil
    let warnings = partial ? ["Partial results. Narrow the scope or filters and retry."] : []
    return .items(items, next: next, warnings: warnings)
  }

  func sortedPage(_ rows: [FileEntry]) throws -> ToolResult {
    let sort = try args.string("sort") ?? "name"
    let descending = try args.string("order") == "desc"
    let ordered = rows.sorted { lhs, rhs in
      let (a, b) = descending ? (rhs, lhs) : (lhs, rhs)
      switch sort {
      case "size" where a.info.st_size != b.info.st_size: return a.info.st_size < b.info.st_size
      case "created" where a.created != b.created: return a.created < b.created
      case "modified" where a.modified != b.modified: return a.modified < b.modified
      case "name" where a.name != b.name: return a.name < b.name
      default: return a.path.utf8.lexicographicallyPrecedes(b.path.utf8)
      }
    }
    return page(ordered) { $0.json }
  }

  func list() throws -> ToolResult {
    guard let selectedFolder else { throw ToolError.invalid("Missing path") }
    return try sortedPage(children(selectedFolder))
  }

  func tree() throws -> ToolResult {
    var entries: [(FileEntry, Int)] = []
    try walk(depth: args.int("depth") ?? 3) { _, entry, level in
      guard entries.count < 500 else {
        partial = true
        return false
      }
      entries.append((entry, level))
      return true
    }
    return page(entries) { $0.0.json.merging(["depth": .from($0.1)]) }
  }
}
