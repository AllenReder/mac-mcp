import CoreLocation
import Foundation
import MacMCPCore
import MapKit

/// Place resolution and current location.
public enum Geo {
  public struct Resolved: Sendable {
    public let lat: Double
    public let lon: Double
    public let name: String?
    public let address: String?
  }

  /// Resolve a PlaceSpec to coordinates. Uses MapKit for queries and CoreLocation for current location.
  public static func resolve(_ place: PlaceSpec) async throws -> Resolved {
    switch place {
    case .coordinate(let lat, let lon, let name):
      return Resolved(lat: lat, lon: lon, name: name, address: nil)
    case .current:
      let loc = try await currentLocation(precise: true)
      return Resolved(lat: loc.coordinate.latitude, lon: loc.coordinate.longitude, name: "Current Location", address: nil)
    case .query(let q):
      let req = MKLocalSearch.Request()
      req.naturalLanguageQuery = q
      let resp: MKLocalSearch.Response
      do { resp = try await MKLocalSearch(request: req).start() } catch {
        throw ToolError(.notFound, "Location not found: \(q)", details: .string(String(describing: error)))
      }
      guard let item = resp.mapItems.first else { throw ToolError(.notFound, "Location not found: \(q)") }
      #if compiler(>=6.2)
      if #available(macOS 26.0, *) {
        let c = item.location.coordinate
        return Resolved(lat: c.latitude, lon: c.longitude, name: item.name, address: item.address?.fullAddress)
      }
      #endif
      let p = item.placemark
      let c = p.coordinate
      return Resolved(lat: c.latitude, lon: c.longitude, name: item.name, address: p.title)
    }
  }

  /// Request location authorization and wait for the user's response (up to 60 seconds).
  public static func requestAuthorization() async -> CLAuthorizationStatus {
    await LocationRequest.run { manager in manager.requestWhenInUseAuthorization() }.status
  }

  /// Fetch the current location once.
  public static func currentLocation(precise: Bool) async throws -> CLLocation {
    let r = await LocationRequest.run(precise: precise) { manager in
      if manager.authorizationStatus == .notDetermined { manager.requestWhenInUseAuthorization() }
      manager.requestLocation()
    }
    if let loc = r.location { return loc }
    switch r.status {
    case .notDetermined:
      throw ToolError(.permissionNotDetermined, "Location permission has not been granted yet", fix: "Call access_request(domain: \"location\")")
    case .denied, .restricted:
      throw ToolError(.permissionDenied, "Location permission was denied", fix: "Allow mac-mcp in System Settings > Privacy & Security > Location Services")
    default:
      throw ToolError(.timeout, "Failed to obtain current location" + (r.error.map { ": \($0.localizedDescription)" } ?? ""))
    }
  }
}

/// One-shot CLLocationManager request. Must be created and handle callbacks on the main thread.
@MainActor
final class LocationRequest: NSObject, CLLocationManagerDelegate {
  struct Result {
    var status: CLAuthorizationStatus
    var location: CLLocation?
    var error: Error?
  }

  private let manager = CLLocationManager()
  private var continuation: CheckedContinuation<Result, Never>?
  private var waitingForLocation = false
  private static var active: Set<LocationRequest> = []

  static func run(precise: Bool = false, timeout: TimeInterval = 60, _ start: @escaping (CLLocationManager) -> Void)
    async -> Result
  {
    await withCheckedContinuation { (c: CheckedContinuation<Result, Never>) in
      Task { @MainActor in
        let r = LocationRequest()
        active.insert(r)
        r.continuation = c
        r.manager.delegate = r
        r.manager.desiredAccuracy = precise ? kCLLocationAccuracyBest : kCLLocationAccuracyKilometer
        r.waitingForLocation = true
        start(r.manager)
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { r.finish(nil, nil) }
      }
    }
  }

  private func finish(_ location: CLLocation?, _ error: Error?) {
    guard let c = continuation else { return }
    continuation = nil
    Self.active.remove(self)
    c.resume(returning: Result(status: manager.authorizationStatus, location: location, error: error))
  }

  nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
    Task { @MainActor in
      let s = manager.authorizationStatus
      if s == .denied || s == .restricted { self.finish(nil, nil) }
      if s == .authorizedAlways && self.waitingForLocation { manager.requestLocation() }
    }
  }

  nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
    Task { @MainActor in self.finish(locations.last, nil) }
  }

  nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
    Task { @MainActor in
      if (error as? CLError)?.code == .locationUnknown { return }
      self.finish(nil, error)
    }
  }
}
