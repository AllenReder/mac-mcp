import Darwin
import Foundation
import MacMCPCore

struct FileEntry {
  let path: String
  let info: stat

  var name: String { (path as NSString).lastPathComponent }
  var directory: Bool { info.st_mode & S_IFMT == S_IFDIR }
  var local: Bool { info.st_flags & UInt32(SF_DATALESS) == 0 }
  var modified: Date { date(info.st_mtimespec) }
  var created: Date { date(info.st_birthtimespec) }
  var version: String {
    let m = info.st_mtimespec
    let c = info.st_ctimespec
    return "\(info.st_dev)-\(info.st_ino)-\(info.st_size)-\(m.tv_sec)-\(m.tv_nsec)-\(c.tv_sec)-\(c.tv_nsec)"
  }

  private func date(_ t: timespec) -> Date {
    Date(timeIntervalSince1970: Double(t.tv_sec) + Double(t.tv_nsec) / 1_000_000_000)
  }

  var json: JSON {
    JSON.obj([
      "path": path, "name": name, "kind": directory ? "directory" : "file", "local": local,
      "size": directory ? nil : info.st_size, "created": created, "modified": modified, "version": version,
    ])
  }
}

/// Owns a checked descriptor. Reads use this descriptor even if the original path is replaced.
final class OpenedItem {
  let fd: Int32
  let entry: FileEntry

  init(fd: Int32, entry: FileEntry) {
    self.fd = fd
    self.entry = entry
  }

  deinit { close(fd) }

  func checkVersion() throws {
    var info = stat()
    guard fstat(fd, &info) == 0, FileEntry(path: entry.path, info: info).version == entry.version else {
      throw ToolError(.conflict, "File changed while reading. Start again.")
    }
  }
}

/// One authorization snapshot per call. Resolve from a granted directory descriptor, never
/// follow symlinks, and check the opened object before inspecting its contents.
struct FileAccess {
  let roots: [String]
  let policy: FilesystemConfig
  private let configFile: stat?
  static let denied = ToolError(.permissionDenied, "Path is outside the allowed scope or inaccessible")

  init(_ config: Config) throws {
    let settings = config.filesystem
    guard settings.canRead else { throw Self.denied }
    policy = settings
    var info = stat()
    configFile = stat(config.sourcePath, &info) == 0 ? info : nil
    var scopes: [String] = []
    for root in settings.readRoots.sorted() {
      guard
        root.utf8.split(separator: UInt8(ascii: "/")).allSatisfy({
          Self.allowedName(String(decoding: $0, as: UTF8.self), policy: settings, withinRoot: false)
        })
      else { continue }
      if !scopes.contains(where: { Self.contains(root, in: $0) }) { scopes.append(root) }
    }
    roots = scopes
  }

  static func contains(_ path: String, in root: String) -> Bool {
    path.utf8.elementsEqual(root.utf8) || path.utf8.starts(with: (root + "/").utf8)
  }

  func permitsPath(_ path: String) -> Bool {
    guard let root = roots.first(where: { Self.contains(path, in: $0) }) else { return false }
    return path.utf8.dropFirst(root.utf8.count).split(separator: UInt8(ascii: "/")).allSatisfy {
      Self.allowedName(String(decoding: $0, as: UTF8.self), policy: policy)
    }
  }

  static func allowedName(_ name: String, policy: FilesystemConfig, withinRoot: Bool = true) -> Bool {
    if name.utf8.contains(UInt8(ascii: "/")) || name.utf8.contains(0) { return false }
    if !policy.showHidden && name.utf8.first == UInt8(ascii: ".") { return false }
    let key = name.precomposedStringWithCanonicalMapping.lowercased()
    if [".", "..", ".ssh", ".aws", ".gnupg", ".git", ".env", ".config", ".netrc", "keychains", ".trash", ".trashes"].contains(key)
      || key.hasPrefix(".mac-mcp-stage-")
      || key.hasPrefix(".env.") || key.hasSuffix(".pem") || key.hasSuffix(".key")
    {
      return false
    }
    // User patterns apply to names beneath the grant, never to system ancestors such as /private/var.
    return !withinRoot || !policy.exclude.contains { fnmatch($0, key, FNM_NOESCAPE) == 0 }
  }

  private func allowed(_ info: stat, metadataOnly: Bool = false) -> Bool {
    if !policy.showHidden && info.st_flags & UInt32(UF_HIDDEN) != 0 { return false }
    if !metadataOnly && info.st_flags & UInt32(SF_DATALESS) != 0 { return false }
    if let configFile, info.st_dev == configFile.st_dev && info.st_ino == configFile.st_ino { return false }
    switch info.st_mode & S_IFMT {
    case S_IFDIR: return true
    case S_IFREG: return info.st_nlink == 1
    default: return false
    }
  }

  private func checked(_ fd: Int32, path: String, expected: stat? = nil) throws -> OpenedItem {
    guard fd >= 0 else {
      if errno == ENOENT { throw ToolError.notFound("file or directory") }
      throw Self.denied
    }
    var info = stat()
    guard fstat(fd, &info) == 0, allowed(info),
      expected.map({ $0.st_dev == info.st_dev && $0.st_ino == info.st_ino }) ?? true
    else {
      close(fd)
      throw Self.denied
    }
    return OpenedItem(fd: fd, entry: FileEntry(path: path, info: info))
  }

  func openPath(_ input: String) throws -> OpenedItem {
    let path = try FilesystemConfig.absolutePath(input)
    guard let root = roots.first(where: { Self.contains(path, in: $0) }) else { throw Self.denied }
    var item = try checked(open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC), path: root)
    for component in path.utf8.dropFirst(root.utf8.count).split(separator: UInt8(ascii: "/")) {
      let name = String(decoding: component, as: UTF8.self)
      item = try openChild(try child(name, in: item), in: item)
    }
    return item
  }

  /// Leaf metadata can be obtained without opening a cloud placeholder.
  func metadata(_ input: String) throws -> FileEntry {
    let path = try FilesystemConfig.absolutePath(input)
    if roots.contains(path) { return try openPath(path).entry }
    let parent = try openPath((path as NSString).deletingLastPathComponent)
    return try child((path as NSString).lastPathComponent, in: parent, metadataOnly: true)
  }

  func child(_ name: String, in parent: OpenedItem, metadataOnly: Bool = false) throws -> FileEntry {
    guard parent.entry.directory, Self.allowedName(name, policy: policy) else { throw Self.denied }
    var info = stat()
    guard fstatat(parent.fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
      if errno == ENOENT { throw ToolError.notFound("file or directory") }
      throw Self.denied
    }
    let path = parent.entry.path + "/" + name
    guard path.utf8.count < PATH_MAX, info.st_dev == parent.entry.info.st_dev, allowed(info, metadataOnly: metadataOnly) else {
      throw Self.denied
    }
    return FileEntry(path: path, info: info)
  }

  func openChild(_ entry: FileEntry, in parent: OpenedItem) throws -> OpenedItem {
    guard entry.local else { throw ToolError.unsupported("Download this item explicitly before opening it") }
    let flags = O_RDONLY | O_NONBLOCK | O_NOCTTY | O_CLOEXEC | O_NOFOLLOW
    return try checked(openat(parent.fd, entry.name, flags), path: entry.path, expected: entry.info)
  }
}
