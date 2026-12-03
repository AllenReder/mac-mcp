import CoreLocation
import Foundation
import ImageIO
import MacMCPCore
import Photos

/// Type mappings, export resource selection/naming, and resize math for Photos. Pure logic without accessing the photo library, directly usable in unit tests.
enum PhotosModel {
  // MARK: - Types

  static let subtypeNames: [(name: String, value: PHAssetMediaSubtype)] = [
    ("screenshot", .photoScreenshot),
    ("live", .photoLive),
    ("portrait", .photoDepthEffect),
    ("panorama", .photoPanorama),
    ("hdr", .photoHDR),
    ("slomo", .videoHighFrameRate),
    ("timelapse", .videoTimelapse),
    ("cinematic", .videoCinematic),
    ("streamed", .videoStreamed),
    ("spatial", .spatialMedia),
  ]

  static var subtypeEnum: [String] { subtypeNames.map(\.name) }

  static func subtypes(_ s: PHAssetMediaSubtype) -> [String] {
    subtypeNames.filter { s.contains($0.value) }.map(\.name)
  }

  static func subtypeMask(_ names: [String]) throws -> PHAssetMediaSubtype {
    var m: PHAssetMediaSubtype = []
    for n in names {
      guard let v = subtypeNames.first(where: { $0.name == n })?.value else {
        throw ToolError.invalid("Invalid subtype \"\(n)\"; expected one of: \(subtypeEnum.joined(separator: ", "))")
      }
      m.insert(v)
    }
    return m
  }

  static func mediaTypeName(_ t: PHAssetMediaType) -> String {
    switch t {
    case .image: return "photo"
    case .video: return "video"
    case .audio: return "audio"
    default: return "unknown"
    }
  }

  static func mediaType(_ name: String) -> PHAssetMediaType? {
    switch name {
    case "photo": return .image
    case "video": return .video
    default: return nil
    }
  }

  static func resourceTypeName(_ t: PHAssetResourceType) -> String {
    switch t {
    case .photo: return "photo"
    case .video: return "video"
    case .audio: return "audio"
    case .alternatePhoto: return "alternate_photo"
    case .fullSizePhoto: return "full_size_photo"
    case .fullSizeVideo: return "full_size_video"
    case .adjustmentData: return "adjustment_data"
    case .adjustmentBasePhoto: return "adjustment_base_photo"
    case .pairedVideo: return "paired_video"
    case .fullSizePairedVideo: return "full_size_paired_video"
    case .adjustmentBasePairedVideo: return "adjustment_base_paired_video"
    case .adjustmentBaseVideo: return "adjustment_base_video"
    case .photoProxy: return "photo_proxy"
    @unknown default: return "other"
    }
  }

  // MARK: - Export

  struct Resource: Equatable {
    let type: PHAssetResourceType
    let filename: String
  }

  /// Selects asset resources to export.
  /// - original: original photo/video/audio, the companion in RAW+JPEG, and Live Photo paired video.
  /// - current: full-size edited version if available, otherwise original; includes paired video for Live Photos.
  static func select(_ resources: [Resource], version: String) -> [Resource] {
    func first(_ t: PHAssetResourceType) -> Resource? { resources.first { $0.type == t } }
    if version == "original" {
      let keep: [PHAssetResourceType] = [.photo, .video, .audio, .alternatePhoto, .pairedVideo]
      return resources.filter { keep.contains($0.type) }
    }
    var out: [Resource] = []
    if let p = first(.fullSizePhoto) ?? first(.photo) { out.append(p) }
    if let v = first(.fullSizeVideo) ?? first(.video) { out.append(v) }
    if let pv = first(.fullSizePairedVideo) ?? first(.pairedVideo) { out.append(pv) }
    if out.isEmpty, let a = first(.audio) { out.append(a) }
    return out
  }

  /// Computes an export filename using the original asset's stem and the chosen resource's extension (edited versions are often named FullSizeRender.jpeg).
  /// Disambiguates collisions within an export batch with " (2)", " (3)", etc.; `used` tracks taken names case-insensitively.
  static func exportName(for r: Resource, all: [Resource], used: inout Set<String>) -> String {
    let base = all.first { $0.type == .photo }?.filename ?? all.first { $0.type == .video }?.filename
      ?? all.first?.filename ?? r.filename
    var stem = (base as NSString).deletingPathExtension
    if stem.isEmpty { stem = "asset" }
    let ext = (r.filename as NSString).pathExtension
    func make(_ n: Int) -> String {
      let s = n == 1 ? stem : "\(stem) (\(n))"
      return ext.isEmpty ? s : "\(s).\(ext)"
    }
    var n = 1
    var name = make(n)
    while used.contains(name.lowercased()) {
      n += 1
      name = make(n)
    }
    used.insert(name.lowercased())
    return name
  }

  // MARK: - Preview

  /// Fits dimensions so the longest edge does not exceed `maxPixels`, without upscaling smaller images.
  static func fit(width: Int, height: Int, maxPixels: Int) -> (width: Int, height: Int, scaled: Bool) {
    guard width > 0, height > 0 else { return (maxPixels, maxPixels, true) }
    let long = max(width, height)
    if long <= maxPixels { return (width, height, false) }
    let s = Double(maxPixels) / Double(long)
    return (max(1, Int((Double(width) * s).rounded())), max(1, Int((Double(height) * s).rounded())), true)
  }

  // MARK: - EXIF

  /// Extracts EXIF, TIFF, and GPS dictionaries from ImageIO properties, stripping binary values.
  static func exif(_ props: [String: Any]) -> JSON {
    var o: [String: JSON] = [:]
    let groups: [(String, String)] = [
      ("exif", kCGImagePropertyExifDictionary as String),
      ("tiff", kCGImagePropertyTIFFDictionary as String),
      ("gps", kCGImagePropertyGPSDictionary as String),
    ]
    for (name, key) in groups {
      guard let d = props[key] as? [String: Any] else { continue }
      let clean = d.filter { !($0.value is Data) }
      if !clean.isEmpty { o[name] = JSON.from(clean) }
    }
    for k in [kCGImagePropertyPixelWidth, kCGImagePropertyPixelHeight, kCGImagePropertyOrientation, kCGImagePropertyColorModel, kCGImagePropertyProfileName] {
      if let v = props[k as String] { o[(k as String)] = JSON.from(v) }
    }
    return .object(o)
  }

  // MARK: - Location

  static func distance(lat1: Double, lon1: Double, lat2: Double, lon2: Double) -> Double {
    CLLocation(latitude: lat1, longitude: lon1).distance(from: CLLocation(latitude: lat2, longitude: lon2))
  }
}
