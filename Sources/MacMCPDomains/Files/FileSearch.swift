import Foundation
import MacMCPCore

extension FileBrowser {
  func search() async throws -> ToolResult {
    let query = try args.string("query") ?? ""
    let modifiedAfter = try args.date("modified_after")?.date
    let modifiedBefore = try args.date("modified_before")?.date
    let createdAfter = try args.date("created_after")?.date
    let createdBefore = try args.date("created_before")?.date
    let minSize = try args.int("min_size") ?? 0
    let maxSize = try args.int("max_size") ?? Int.max
    guard minSize <= maxSize, (modifiedAfter ?? .distantPast) <= (modifiedBefore ?? .distantFuture),
      (createdAfter ?? .distantPast) <= (createdBefore ?? .distantFuture)
    else {
      throw ToolError.invalid("Invalid search range")
    }
    func matches(_ entry: FileEntry) -> Bool {
      acceptsFile(entry)
        && (query.isEmpty || entry.name.range(of: query, options: .caseInsensitive) != nil)
        && (minSize...maxSize).contains(Int(entry.info.st_size))
        && (modifiedAfter.map { entry.modified >= $0 } ?? true)
        && (modifiedBefore.map { entry.modified < $0 } ?? true)
        && (createdAfter.map { entry.created >= $0 } ?? true)
        && (createdBefore.map { entry.created < $0 } ?? true)
    }
    var entries: [FileEntry] = []
    if try args.bool("indexed") == true {
      guard !query.isEmpty else { throw ToolError.invalid("Indexed search requires a filename query") }
      if !scopes.isEmpty, let paths = try await Self.spotlight(query, scopes: scopes) {
        for path in paths {
          try Task.checkCancellation()
          if let entry = indexedEntry(path), matches(entry) { entries.append(entry) }
        }
        if !entries.isEmpty {
          return try sortedPage(entries).withWarnings(["Spotlight results may omit unindexed files."])
        }
      }
    }
    try walk { _, entry, _ in
      if matches(entry) { entries.append(entry) }
      return true
    }
    return try sortedPage(entries)
  }

  /// Treat every index hit as untrusted, including the claimed directory and all metadata.
  func indexedEntry(_ candidate: String) -> FileEntry? {
    guard let path = try? FilesystemConfig.absolutePath(candidate),
      scopes.contains(where: { FileAccess.contains(path, in: $0) })
    else { return nil }
    return try? access.metadata(path)
  }

  @MainActor
  private static func spotlight(_ text: String, scopes: [String]) async throws -> [String]? {
    let query = NSMetadataQuery()
    query.searchScopes = scopes.map { URL(fileURLWithPath: $0, isDirectory: true) }
    query.predicate = NSPredicate(format: "%K CONTAINS[c] %@", NSMetadataItemFSNameKey, text)
    guard query.start() else { return nil }
    defer { query.stop() }
    let deadline = ContinuousClock.now + .seconds(2)
    while query.isGathering {
      guard .now < deadline, query.resultCount <= 2000 else { return nil }
      try await Task.sleep(for: .milliseconds(25))
    }
    query.disableUpdates()
    guard query.resultCount <= 2000 else { return nil }
    return (0..<query.resultCount).compactMap { i in
      (query.result(at: i) as? NSMetadataItem)?.value(forAttribute: NSMetadataItemPathKey) as? String
    }
  }
}
