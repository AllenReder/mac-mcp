import Darwin
import Foundation
import MacMCPCore

/// Name relative to a pinned, authorized parent directory. An absent leaf can only be
/// published with an exclusive rename. A missing parent is never created implicitly.
struct FileTarget {
  let parent: OpenedItem
  let name: String
  let path: String
  let existing: FileEntry?

  enum Intent { case source, write, remove }

  init(_ input: String, intent: Intent, access: FileAccess, metadataOnly: Bool = false) throws {
    let path = try FilesystemConfig.absolutePath(input)
    let name = (path as NSString).lastPathComponent
    let directory = (path as NSString).deletingLastPathComponent
    let policy = access.policy
    let grants: [String]
    switch intent {
    case .source: grants = access.roots
    case .write: grants = policy.writeRoots
    case .remove: grants = policy.deleteRoots
    }
    guard !name.isEmpty, FileAccess.allowedName(name, policy: policy),
      grants.contains(where: { FileAccess.contains(directory, in: $0) })
    else { throw FileAccess.denied }
    if intent != .source {
      // Never replace or remove a grant, including ancestors of nested grants.
      let protected = policy.readRoots + policy.writeRoots + policy.deleteRoots
      guard !protected.contains(where: { FileAccess.contains($0.lowercased(), in: path.lowercased()) }) else {
        throw FileAccess.denied
      }
    }
    let folder = try access.openPath(directory)
    guard folder.entry.directory else { throw ToolError.invalid("Expected a directory parent") }
    self.parent = folder
    self.path = path
    self.name = name
    do { existing = try access.child(name, in: folder, metadataOnly: metadataOnly) } catch let error as ToolError
      where error.code == .notFound
    { existing = nil }
  }

  func required(_ version: String? = nil) throws -> FileEntry {
    guard let existing else { throw ToolError.notFound("source item") }
    if let version, existing.version != version { throw Self.changed }
    return existing
  }

  func requireMissing() throws {
    if existing != nil { throw ToolError(.conflict, "Destination already exists") }
  }

  static let changed = ToolError(.conflict, "File or directory changed. Refresh its version and preview again.")

  func verify(_ access: FileAccess) throws {
    try Task.checkCancellation()
    let actual = try access.openPath(parent.entry.path)
    guard actual.entry.info.st_dev == parent.entry.info.st_dev, actual.entry.info.st_ino == parent.entry.info.st_ino else {
      throw Self.changed
    }
    if let existing {
      guard try access.child(name, in: actual, metadataOnly: !existing.local).version == existing.version else {
        throw Self.changed
      }
    } else {
      var s = stat()
      guard fstatat(actual.fd, name, &s, AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT else { throw Self.changed }
    }
  }

  static func error(_ operation: String, _ code: Int32 = errno) -> ToolError {
    switch code {
    case EEXIST, ENOTEMPTY: return ToolError(.conflict, "Destination already exists")
    case EACCES, EPERM, ELOOP, EROFS: return FileAccess.denied
    case EXDEV: return .unsupported("Moves must stay on one volume")
    default: return .app("\(operation) failed (\(code))")
    }
  }

  func isStagedItem(_ fd: Int32, named temporary: String) -> Bool {
    var opened = stat()
    var current = stat()
    return fstat(fd, &opened) == 0 && fstatat(parent.fd, temporary, &current, AT_SYMLINK_NOFOLLOW) == 0
      && opened.st_dev == current.st_dev && opened.st_ino == current.st_ino
  }

  /// Stage in the destination directory so publication is atomic and never follows a link.
  func stageFile(_ access: FileAccess, original: OpenedItem? = nil, populate: (Int32) throws -> Void) throws {
    let temporary = ".mac-mcp-stage-" + UUID().uuidString
    let fd = openat(parent.fd, temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { throw Self.error("Create temporary file") }
    var published = false
    defer {
      if !published && isStagedItem(fd, named: temporary) { unlinkat(parent.fd, temporary, 0) }
      close(fd)
    }
    try populate(fd)
    if let original {
      let info = original.entry.info
      guard info.st_uid == getuid(), info.st_mode & 0o6000 == 0 else { throw FileAccess.denied }
      let writable = openat(parent.fd, name, O_WRONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | O_NOCTTY)
      guard writable >= 0 else { throw FileAccess.denied }
      defer { close(writable) }
      var checked = stat()
      guard fstat(writable, &checked) == 0, checked.st_ino == info.st_ino, checked.st_dev == info.st_dev else { throw Self.changed }
      guard fcopyfile(original.fd, fd, nil, copyfile_flags_t(COPYFILE_METADATA)) == 0,
        fchmod(fd, info.st_mode & 0o777) == 0
      else { throw Self.error("Preserve metadata") }
      try original.checkVersion()
    }
    guard fsync(fd) == 0 else { throw Self.error("Sync file") }
    try verify(access)
    guard isStagedItem(fd, named: temporary) else { throw Self.changed }
    let flags = original == nil ? UInt32(RENAME_EXCL) : 0
    guard renameatx_np(parent.fd, temporary, parent.fd, name, flags) == 0 else { throw Self.error("Publish file") }
    published = true
  }
}
