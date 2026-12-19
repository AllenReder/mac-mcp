import Foundation

/// Opt-in grants for general purpose file tools. Legacy [files] roots never enter this policy.
public struct FilesystemConfig: Sendable, Equatable {
  public private(set) var enabled = false
  public private(set) var readRoots: [String] = []
  public private(set) var writeRoots: [String] = []
  public private(set) var deleteRoots: [String] = []
  public private(set) var exclude: [String] = []
  public private(set) var showHidden = false
  public var canRead: Bool { enabled && !readRoots.isEmpty }
  public var canWrite: Bool { canRead && !writeRoots.isEmpty }
  public var canTrash: Bool { canRead && !deleteRoots.isEmpty }

  public init() {}

  init(_ raw: TOML.Value) throws {
    guard case .table(let table) = raw else { throw ToolError.invalid("config.toml: [filesystem] must be a table") }
    for (key, value) in table {
      switch (key, value) {
      case ("enabled", .bool(let flag)): enabled = flag
      case ("show_hidden", .bool(let flag)): showHidden = flag
      case ("read_roots", .array), ("write_roots", .array), ("delete_roots", .array):
        guard let paths = value.stringArray, paths.count <= 64 else {
          throw ToolError.invalid("filesystem.\(key) must be an array of up to 64 absolute or ~/ paths")
        }
        let roots = try paths.map { try Self.absolutePath($0) }
        switch key {
        case "write_roots": writeRoots = roots
        case "delete_roots": deleteRoots = roots
        default: readRoots = roots
        }
      case ("exclude", .array):
        guard let patterns = value.stringArray, patterns.count <= 128 else {
          throw ToolError.invalid("filesystem.exclude must be an array of up to 128 name patterns")
        }
        exclude = try patterns.map { pattern in
          // Each component is checked, so **/name/** and name both exclude the whole subtree.
          var name = pattern
          if name.hasPrefix("**/") { name.removeFirst(3) }
          if name.hasSuffix("/**") { name.removeLast(3) }
          guard !name.isEmpty, name.utf8.count <= 255, !name.utf8.contains(UInt8(ascii: "/")), !name.utf8.contains(0) else {
            throw ToolError.invalid("filesystem.exclude expects filename patterns such as *.log or **/build/**")
          }
          return name.precomposedStringWithCanonicalMapping.lowercased()
        }
      default: throw ToolError.invalid("config.toml: unknown or invalid filesystem.\(key)")
      }
    }
    for root in writeRoots + deleteRoots {
      guard readRoots.contains(where: { root.utf8.elementsEqual($0.utf8) || root.utf8.starts(with: ($0 + "/").utf8) }) else {
        throw ToolError.invalid("Each write or delete root must be inside a read root")
      }
    }
  }

  /// Pure lexical normalization. Never consult the filesystem on behalf of an untrusted input path.
  public static func absolutePath(_ input: String) throws -> String {
    let path: String
    if input == "~" || input.hasPrefix("~/") {
      path = NSHomeDirectory() + input.dropFirst()
    } else {
      path = input
    }
    let parts = path.utf8.split(separator: UInt8(ascii: "/")).map { String(decoding: $0, as: UTF8.self) }
    guard path.hasPrefix("/"), !path.utf8.contains(0), path.utf8.count < PATH_MAX,
      !parts.isEmpty, !parts.contains(".."), !parts.contains(".")
    else {
      throw ToolError.invalid("Use an absolute or ~/ path without . or .. components below the volume root")
    }
    // macOS aliases. All other symlinks, including those in configured roots, are refused.
    let prefix = ["tmp", "var", "etc"].contains(parts[0]) ? "/private/" : "/"
    return prefix + parts.joined(separator: "/")
  }
}
