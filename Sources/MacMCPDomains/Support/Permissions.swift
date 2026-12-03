import AppKit
import Contacts
import CoreLocation
import EventKit
import Foundation
import MacMCPCore
import Photos
import UserNotifications

/// Permission status probing and requests. Status values: granted / write_only / denied / not_determined / restricted / n/a / app_not_running.
public struct PermissionChecker: PermissionChecking {
  public init() {}

  public func status(of permission: Permission) async -> String {
    switch permission {
    case .reminders: return Self.ekStatus(.reminder)
    case .calendar: return Self.ekStatus(.event)
    case .contacts:
      switch CNContactStore.authorizationStatus(for: .contacts) {
      case .authorized, .limited: return "granted"
      case .denied: return "denied"
      case .restricted: return "restricted"
      case .notDetermined: return "not_determined"
      @unknown default: return "denied"
      }
    case .photos:
      switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
      case .authorized, .limited: return "granted"
      case .denied: return "denied"
      case .restricted: return "restricted"
      case .notDetermined: return "not_determined"
      @unknown default: return "denied"
      }
    case .location:
      guard CLLocationManager.locationServicesEnabled() else { return "denied" }
      switch await MainActor.run(body: { CLLocationManager().authorizationStatus }) {
      case .authorizedAlways: return "granted"
      case .denied: return "denied"
      case .restricted: return "restricted"
      case .notDetermined: return "not_determined"
      @unknown default: return "granted"
      }
    case .fullDiskAccess:
      // These paths are protected by Full Disk Access; open() returns EPERM without it.
      let probes = ["/Library/Messages/chat.db", "/Library/Safari/Bookmarks.plist", "/Library/Safari/History.db", "/Library/Mail"]
      for p in probes {
        let fd = open(NSHomeDirectory() + p, O_RDONLY)
        if fd >= 0 {
          close(fd)
          return "granted"
        }
        if errno == EPERM || errno == EACCES { return "denied" }
      }
      return "n/a"
    case .notifications:
      guard Bundle.main.bundleIdentifier != nil else { return "n/a" }
      let s = await UNUserNotificationCenter.current().notificationSettings()
      switch s.authorizationStatus {
      case .authorized, .provisional, .ephemeral: return "granted"
      case .denied: return "denied"
      case .notDetermined: return "not_determined"
      @unknown default: return "denied"
      }
    case .automation(let bundle):
      return Self.automationStatus(bundle, ask: false)
    }
  }

  static func ekStatus(_ type: EKEntityType) -> String {
    switch EKEventStore.authorizationStatus(for: type) {
    case .fullAccess: return "granted"
    case .writeOnly: return "write_only"
    case .denied: return "denied"
    case .restricted: return "restricted"
    case .notDetermined: return "not_determined"
    @unknown default: return "denied"
    }
  }

  /// Apple Events permission. Cannot be determined when the target app is not running.
  static func automationStatus(_ bundle: String, ask: Bool) -> String {
    let target = NSAppleEventDescriptor(bundleIdentifier: bundle)
    guard let desc = target.aeDesc else { return "denied" }
    let st = AEDeterminePermissionToAutomateTarget(desc, typeWildCard, typeWildCard, ask)
    switch st {
    case noErr: return "granted"
    case OSStatus(errAEEventNotPermitted): return "denied"
    case OSStatus(errAEEventWouldRequireUserConsent): return "not_determined"
    case OSStatus(procNotFound): return "app_not_running"
    default: return "denied"
    }
  }

  /// Request a permission. Returns outcome (prompted / settings_opened / already_granted / denied) and the resulting status.
  public func request(_ permission: Permission, writeOnly: Bool = false) async -> (outcome: String, status: String) {
    let before = await status(of: permission)
    if before == "granted" { return ("already_granted", before) }
    switch permission {
    case .reminders:
      _ = try? await EK.store.requestFullAccessToReminders()
      EK.store.reset()
    case .calendar:
      if writeOnly { _ = try? await EK.store.requestWriteOnlyAccessToEvents() } else {
        _ = try? await EK.store.requestFullAccessToEvents()
      }
      EK.store.reset()
    case .contacts:
      _ = try? await CNContactStore().requestAccess(for: .contacts)
    case .photos:
      _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
    case .location:
      _ = await Geo.requestAuthorization()
    case .fullDiskAccess:
      Self.openSettings("Privacy_AllFiles")
      return ("settings_opened", before)
    case .notifications:
      guard Bundle.main.bundleIdentifier != nil else { return ("denied", "n/a") }
      _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
    case .automation(let bundle):
      if Self.automationStatus(bundle, ask: false) == "app_not_running",
        let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle)
      {
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = false
        cfg.hides = true
        _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: cfg)
        try? await Task.sleep(for: .seconds(2))
      }
      let s = await Task.detached { Self.automationStatus(bundle, ask: true) }.value
      return (s == "granted" ? "prompted" : "denied", s)
    }
    let after = await status(of: permission)
    return (before == "not_determined" ? "prompted" : (after == "granted" ? "prompted" : "denied"), after)
  }

  static func openSettings(_ anchor: String) {
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
      NSWorkspace.shared.open(url)
    }
  }
}
