import Foundation
import MacMCPCore

/// access_read / access_request.
enum AccessTools {
  static var all: [ToolSpec] { [read, request] }

  static let checker = PermissionChecker()

  /// Permissions reported by default in status. Automation lists only common target apps.
  static let defaultPermissions: [Permission] = [
    .reminders, .calendar, .contacts, .photos, .location, .fullDiskAccess, .notifications,
    .automation("com.apple.Notes"), .automation("com.apple.mail"), .automation("com.apple.MobileSMS"),
    .automation("com.apple.Photos"),
  ]

  static func fix(_ p: Permission, _ status: String) -> String? {
    switch status {
    case "granted", "n/a": return nil
    case "not_determined": return "Call access_request(domain: \"\(p.description.split(separator: ":").first!)\"\(p.automationTarget.map { ", target_app: \"\($0)\"" } ?? ""))"
    case "app_not_running": return "Target app is not running so status cannot be determined; access_request will launch it first"
    default: return "Enable the permission for mac-mcp in System Settings > Privacy & Security"
    }
  }

  static var inProcessWarning: String? {
    guard Runtime.mode == "in_process" else { return nil }
    return "Running in-process instead of the background LaunchAgent; macOS attributes TCC permissions to the parent host app and may silently deny domains it does not declare in Info.plist. Run `mac-mcp status` or `mac-mcp install` from inside mac-mcp.app to restore the background agent."
  }

  static func parsePermissions(_ names: [String]?) throws -> [Permission] {
    guard let names else { return defaultPermissions }
    return try names.map {
      guard let p = Permission.parse($0) else { throw ToolError.invalid("Unknown domain: \($0)") }
      return p
    }
  }

  static let read = ToolSpec(
    name: "access_read", title: "Permissions & Capabilities",
    description: "Check macOS permissions and tool availability.",
    group: "core", annotation: .L,
    params: [
      Param("domains", .array(.string), "e.g. reminders, automation:com.apple.Notes; default all common"),
      Param("tool", .string),
    ],
    actions: [
      ActionSpec("status", "Permission statuses & fixes", optional: ["domains"], effect: .read) { args, _ in
        let perms = try parsePermissions(try args.stringArray("domains"))
        var items: [JSON] = []
        for p in perms {
          let s = await checker.status(of: p)
          items.append(JSON.obj(["domain": p.description, "status": s, "fix": fix(p, s)]))
        }
        let process = JSON.obj([
          "mode": Runtime.mode,
          "version": Runtime.version,
          "bundle_id": Bundle.main.bundleIdentifier,
          "executable": Bundle.main.executablePath,
        ])
        var warnings: [String] = []
        if let w = inProcessWarning { warnings.append(w) }
        if let err = Runtime.configError?() { warnings.append("Config error: \(err)") }
        return ToolResult(
          ["items": .array(items), "process": process],
          summary: "\(items.count) \(items.count == 1 ? "permission" : "permissions")")
          .withWarnings(warnings)
      },
      ActionSpec("capabilities", "Tool availability, policies & permissions", optional: ["tool"], effect: .read) {
        args, ctx in
        guard let registry = Runtime.registry else { throw ToolError.app("Registry not initialized") }
        let only = try args.string("tool")
        var items: [JSON] = []
        for t in registry.tools where only == nil || t.name == only {
          var actions: [JSON] = []
          for a in t.actions {
            var perms: [JSON] = []
            for p in a.permissions {
              perms.append(JSON.obj(["name": p.description, "status": await checker.status(of: p)]))
            }
            let avail = a.availability()
            var reason: String?
            switch avail {
            case .unverified(let r), .unavailable(let r): reason = r
            case .verified: break
            }
            actions.append(
              JSON.obj([
                "action": a.name.isEmpty ? nil : a.name,
                "availability": avail.label,
                "reason": reason,
                "policy": registry.policy(t, a, config: ctx.config).0,
                "visible": registry.isVisible(t, a, config: ctx.config),
                "effect": a.effect.rawValue,
                "permissions": perms.isEmpty ? nil : JSON.array(perms),
              ]))
          }
          items.append(
            JSON.obj([
              "tool": t.name, "group": t.group, "exposed": registry.isExposed(t, config: ctx.config),
              "actions": JSON.array(actions),
            ]))
        }
        if let only, items.isEmpty { throw ToolError.notFound("tool \(only)") }
        return .items(items)
      },
    ])

  static let request = ToolSpec(
    name: "access_request", title: "Request Permission",
    description: "Request a macOS permission (triggers system prompt or opens System Settings).",
    group: "core", annotation: .I,
    params: [
      Param(
        "domain",
        .enumeration([
          "reminders", "calendar", "contacts", "photos", "location", "full_disk_access", "notifications",
          "automation",
        ])),
      Param("capability", .enumeration(["full", "write_only"]), "Calendar level (default full)"),
      Param("target_app", .string, "Target bundle ID for automation (e.g. com.apple.Notes)"),
    ],
    actions: [
      ActionSpec("", "Request a permission", required: ["domain"], optional: ["capability", "target_app"], effect: .create) {
        args, _ in
        let domain = try args.requiredString("domain")
        let p: Permission
        if domain == "automation" {
          guard let app = try args.string("target_app") else { throw ToolError.invalid("automation requires target_app") }
          p = .automation(app)
        } else {
          guard let parsed = Permission.parse(domain) else { throw ToolError.invalid("Unknown domain: \(domain)") }
          p = parsed
        }
        let (outcome, status) = await checker.request(p, writeOnly: try args.string("capability") == "write_only")
        let warnings = status == "granted" ? [] : (inProcessWarning.map { [$0] } ?? [])
        return ToolResult.receipt(JSON.obj(["domain": p.description, "outcome": outcome, "status": status, "fix": fix(p, status)]))
          .withWarnings(warnings)
      },
    ])
}

extension Permission {
  var automationTarget: String? {
    if case .automation(let b) = self { return b }
    return nil
  }
}
