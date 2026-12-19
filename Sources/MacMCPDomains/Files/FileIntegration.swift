import AppKit
import Foundation
import MacMCPCore

protocol CloudFileManager {
  func isUbiquitousItem(at url: URL) -> Bool
  func startDownloadingUbiquitousItem(at url: URL) throws
}

extension FileManager: CloudFileManager {}

extension FileEntry {
  /// Finder and iCloud require URLs. Bind to the inspected object's identity and
  /// verify the reference before handing it to the system.
  func reference() throws -> URL {
    let url = URL(fileURLWithPath: path, isDirectory: directory)
    guard let ref = (url as NSURL).fileReferenceURL() else {
      throw ToolError.unsupported("File references unavailable on this volume")
    }
    var s = stat()
    guard lstat(ref.path, &s) == 0, s.st_dev == info.st_dev, s.st_ino == info.st_ino else { throw FileTarget.changed }
    return ref
  }

  func finderMetadata() throws -> JSON {
    let ref: URL
    do { ref = try reference() } catch let error as ToolError where error.code == .unsupported { return json }
    // Some local volumes return an empty dictionary when iCloud-only keys are requested with tags.
    let tags = local ? try? ref.resourceValues(forKeys: [.tagNamesKey]).tagNames : nil
    let cloud = FileManager.default.isUbiquitousItem(at: ref)
    let status =
      cloud ? try? ref.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus : nil
    return json.merging([
      "tags": tags.map { .from($0) },
      "icloud": .bool(cloud),
      "download_status": status.map { .string($0.rawValue) },
    ])
  }

  func setTags(_ tags: [String]) throws {
    let ref = try reference() as NSURL
    do { try ref.setResourceValue(tags, forKey: .tagNamesKey) } catch {
      throw ToolError.unsupported("Finder tags could not be saved on this volume")
    }
  }

  @MainActor
  func reveal() throws {
    guard UI.isAvailable, NSWorkspace.shared.runningApplications.contains(where: { $0.bundleIdentifier == "com.apple.finder" })
    else {
      throw ToolError.unsupported("Finder requires an active graphical session")
    }
    try Task.checkCancellation()
    NSWorkspace.shared.activateFileViewerSelecting([try reference()])
  }

  /// Stop waiting after 15 seconds. macOS owns the transfer after accepting it.
  func download(_ access: FileAccess, context: ToolContext, cloud: CloudFileManager = FileManager.default) async throws -> JSON {
    try context.config.checkFileGrants()
    let ref = try reference()
    guard cloud.isUbiquitousItem(at: ref) else {
      throw ToolError.unsupported("Only iCloud Drive items can be downloaded")
    }
    if local { return ["status": "available"] }
    do { try cloud.startDownloadingUbiquitousItem(at: ref) } catch {
      throw ToolError.app("iCloud could not start the download")
    }
    let start = ContinuousClock.now
    while ContinuousClock.now < start + .seconds(15) {
      try context.config.checkFileGrants()
      let current = try access.metadata(path)
      guard current.info.st_dev == info.st_dev && current.info.st_ino == info.st_ino else { throw FileTarget.changed }
      if current.local { return ["status": "available"] }
      let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.ubiquitousItemDownloadingErrorKey])
      if values?.ubiquitousItemDownloadingError != nil { throw ToolError.app("iCloud reported a download error") }
      context.progress(Double(start.duration(to: .now).components.seconds), total: 15, message: "Waiting for iCloud")
      try await Task.sleep(for: .milliseconds(500))
    }
    return ["status": "requested", "message": "Check files_read.stat for local availability before opening."]
  }
}
