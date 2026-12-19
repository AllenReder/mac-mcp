import Darwin
import Foundation
import MacMCPCore

/// Unlike a listing, a mutation must account for *every* descendant. Filtering an
/// excluded child here would silently carry it along in a rename or a trash operation.
struct FileTreeChange {
  struct Node {
    let entry: FileEntry
    let children: [Node]
  }

  let root: Node
  let versions: [String: String]
  let bytes: Int64

  init(source: FileTarget, access: FileAccess, copying: Bool) throws {
    var versions: [String: String] = [:]
    var total: Int64 = 0
    func visit(_ entry: FileEntry, in parent: OpenedItem, depth: Int) throws -> Node {
      try Task.checkCancellation()
      guard versions.count < 512, depth <= 32 else {
        throw ToolError.unsupported("Operate on a smaller tree (512 items, depth 32)")
      }
      versions[entry.path] = entry.version
      guard entry.directory else {
        guard entry.info.st_size <= Int64.max - total else { throw ToolError.unsupported("Tree too large") }
        total += entry.info.st_size
        if copying && total > 128 * 1024 * 1024 { throw ToolError.unsupported("Copy up to 128 MiB at a time") }
        return Node(entry: entry, children: [])
      }
      let folder = try access.openChild(entry, in: parent)
      let copy = dup(folder.fd)
      guard copy >= 0 else { throw FileTarget.error("Inspect folder") }
      guard let stream = fdopendir(copy) else {
        close(copy)
        throw FileAccess.denied
      }
      defer { closedir(stream) }
      var children: [Node] = []
      while true {
        errno = 0
        guard let raw = readdir(stream) else {
          guard errno == 0 else { throw FileAccess.denied }
          break
        }
        let name = withUnsafeBytes(of: raw.pointee.d_name) {
          String(bytes: $0.prefix(Int(raw.pointee.d_namlen)), encoding: .utf8)
        }
        guard let name else { throw FileAccess.denied }
        if name == "." || name == ".." { continue }
        let child = try access.child(name, in: folder)
        children.append(try visit(child, in: folder, depth: depth + 1))
      }
      try folder.checkVersion()
      return Node(entry: entry, children: children)
    }
    root = try visit(source.required(), in: source.parent, depth: 0)
    self.versions = versions
    bytes = total
  }

  func verify(source: FileTarget, access: FileAccess) throws {
    try source.verify(access)
    if root.entry.directory {
      let current = try FileTreeChange(source: source, access: access, copying: false)
      guard current.versions == versions else { throw FileTarget.changed }
    }
  }

  func copy(from source: FileTarget, to destination: FileTarget, access: FileAccess, config: Config) throws {
    func copyFile(_ opened: OpenedItem, to fd: Int32) throws {
      guard fcopyfile(opened.fd, fd, nil, copyfile_flags_t(COPYFILE_ALL)) == 0,
        fchmod(fd, opened.entry.info.st_mode & 0o777) == 0
      else { throw FileTarget.error("Copy file") }
      try opened.checkVersion()
    }
    let original = try access.openChild(root.entry, in: source.parent)
    if !root.entry.directory {
      try destination.stageFile(access) { fd in
        try copyFile(original, to: fd)
        try source.verify(access)
        try config.checkFileGrants()
      }
      return
    }

    let stage = ".mac-mcp-stage-" + UUID().uuidString
    let flags = O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_RDONLY
    guard mkdirat(destination.parent.fd, stage, 0o700) == 0 else { throw FileTarget.error("Stage directory") }
    var published = false
    // Cleanup only names created in our private staging tree. Never walk an arbitrary path on failure.
    func discard(_ node: Node, parent: Int32, name: String) {
      if node.entry.directory {
        let fd = openat(parent, name, flags)
        guard fd >= 0 else { return }
        for child in node.children { discard(child, parent: fd, name: child.entry.name) }
        close(fd)
        unlinkat(parent, name, AT_REMOVEDIR)
      } else {
        unlinkat(parent, name, 0)
      }
    }
    func fill(_ node: Node, from folder: OpenedItem, to fd: Int32) throws {
      for child in node.children {
        try Task.checkCancellation()
        let input = try access.openChild(child.entry, in: folder)
        let name = child.entry.name
        if child.entry.directory {
          guard mkdirat(fd, name, 0o700) == 0 else { throw FileTarget.error("Copy directory") }
          let next = openat(fd, name, flags)
          guard next >= 0 else { throw FileTarget.error("Open staged directory") }
          defer { close(next) }
          try fill(child, from: input, to: next)
        } else {
          let output = openat(fd, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
          guard output >= 0 else { throw FileTarget.error("Copy file") }
          defer { close(output) }
          try copyFile(input, to: output)
        }
      }
    }
    let fd = openat(destination.parent.fd, stage, flags)
    guard fd >= 0 else { throw FileTarget.error("Open staged directory") }
    defer {
      if !published && destination.isStagedItem(fd, named: stage) { discard(root, parent: destination.parent.fd, name: stage) }
      close(fd)
    }
    try fill(root, from: original, to: fd)
    try verify(source: source, access: access)
    try destination.verify(access)
    try config.checkFileGrants()
    guard destination.isStagedItem(fd, named: stage) else { throw FileTarget.changed }
    guard renameatx_np(destination.parent.fd, stage, destination.parent.fd, destination.name, UInt32(RENAME_EXCL)) == 0 else {
      throw FileTarget.error("Publish directory")
    }
    published = true
  }

  func move(from source: FileTarget, to destination: FileTarget, access: FileAccess) throws {
    try verify(source: source, access: access)
    try destination.verify(access)
    guard renameatx_np(source.parent.fd, source.name, destination.parent.fd, destination.name, UInt32(RENAME_EXCL)) == 0 else {
      throw FileTarget.error("Move")
    }
  }

  func trash(_ source: FileTarget, access: FileAccess) throws {
    // Ask macOS for this volume's Trash. Move relative to the verified source
    // directory, with exclusive destination naming and no permanent delete fallback.
    let url: URL
    do {
      url = try FileManager.default.url(
        for: .trashDirectory, in: .userDomainMask,
        appropriateFor: URL(fileURLWithPath: source.path), create: true)
    } catch { throw ToolError.unsupported("Trash is unavailable on this volume") }
    try moveToTrash(source, access: access, directory: url)
  }

  func moveToTrash(_ source: FileTarget, access: FileAccess, directory url: URL) throws {
    let trashPath = try FilesystemConfig.absolutePath(url.path)
    let fd = open(trashPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
    guard fd >= 0 else { throw ToolError.unsupported("Cannot access Trash on this volume") }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_dev == source.parent.entry.info.st_dev,
      info.st_uid == getuid()
    else { throw ToolError.unsupported("No user Trash on this volume") }
    try verify(source: source, access: access)
    for name in [source.name, UUID().uuidString + "-" + source.name] {
      if renameatx_np(source.parent.fd, source.name, fd, name, UInt32(RENAME_EXCL)) == 0 { return }
      if errno != EEXIST { throw FileTarget.error("Move to Trash") }
    }
    throw ToolError(.conflict, "Trash destination already exists")
  }
}
