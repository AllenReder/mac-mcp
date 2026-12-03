import Foundation
import MacMCPCore

/// Process-level metadata configured by main.swift at startup. Both bundle ID and version come from Info.plist as the single source of truth.
public enum Runtime {
  public static let version: String =
    (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "0.1.0"
  public static var bundleID: String { Bundle.main.bundleIdentifier ?? "mac-mcp" }
  public static var agentLabel: String { bundleID + ".agent" }
  /// agent: background LaunchAgent process; in_process: launched directly by the client.
  nonisolated(unsafe) public static var mode = "in_process"
  nonisolated(unsafe) public static var configError: (@Sendable () -> String?)?
  nonisolated(unsafe) public static weak var registry: ToolRegistry?
}
