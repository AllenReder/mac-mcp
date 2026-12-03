import Foundation
import MacMCPCore

/// File path arguments: expands ~, canonicalizes, and restricts access to configured allowed roots ([files] roots, defaulting to the home directory).
public enum Paths {
  /// Resolve a path argument. Throws NOT_FOUND when `mustExist` is true and the path does not exist.
  public static func resolve(_ path: String, config: Config, mustExist: Bool = true) throws -> URL {
    let expanded = (path as NSString).expandingTildeInPath
    guard expanded.hasPrefix("/") else { throw ToolError.invalid("Path must be absolute or start with ~: \(path)") }
    let url = canonical(URL(fileURLWithPath: expanded).standardizedFileURL)
    let roots = config.expandedFileRoots.map { canonical(URL(fileURLWithPath: $0).standardizedFileURL).path }
    let p = url.path
    guard roots.contains(where: { p == $0 || p.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }) else {
      throw ToolError(
        .permissionDenied, "Path is outside allowed directories: \(p)",
        fix: "Add its parent directory to [files] roots in \(Config.path)")
    }
    if mustExist && !FileManager.default.fileExists(atPath: p) { throw ToolError.notFound("file \(p)") }
    return url
  }

  /// Canonicalize by resolving symlinks on the nearest existing ancestor directory and appending the remaining components (treats /tmp and /private/tmp as identical).
  static func canonical(_ url: URL) -> URL {
    var existing = url
    var rest: [String] = []
    while !FileManager.default.fileExists(atPath: existing.path), existing.path != "/" {
      rest.insert(existing.lastPathComponent, at: 0)
      existing.deleteLastPathComponent()
    }
    var out = existing.resolvingSymlinksInPath()
    for c in rest { out.appendPathComponent(c) }
    return out
  }

  /// Resolve a list of paths.
  public static func resolveAll(_ paths: [String], config: Config, mustExist: Bool = true) throws -> [URL] {
    try paths.map { try resolve($0, config: config, mustExist: mustExist) }
  }

  /// Output directory: must already exist and be a directory.
  public static func outputDirectory(_ path: String, config: Config) throws -> URL {
    let url = try resolve(path, config: config)
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
      throw ToolError.invalid("Not a directory: \(url.path)")
    }
    return url
  }

  /// Target file: throws CONFLICT if it already exists and overwrite is false.
  public static func outputFile(in dir: URL, name: String, overwrite: Bool) throws -> URL {
    let safe = name.replacingOccurrences(of: "/", with: "_")
    let url = dir.appendingPathComponent(safe)
    if !overwrite && FileManager.default.fileExists(atPath: url.path) {
      throw ToolError(.conflict, "File already exists: \(url.path)", fix: "Pass overwrite: true or choose another directory")
    }
    return url
  }
}
