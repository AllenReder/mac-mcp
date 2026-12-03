import AppKit
import Foundation
import ImageIO
import MacMCPCore
import Photos
import UniformTypeIdentifiers

/// photos_read / photos_write. Deletion is omitted because PhotoKit always shows a system confirmation dialog.
enum PhotosTools {
  static var all: [ToolSpec] { [read, write] }

  static var library: PHPhotoLibrary { PHPhotoLibrary.shared() }

  static let photosBundle = "com.apple.Photos"

  // MARK: - Lookup

  static func assetID(_ a: PHAsset) -> String { TypedID.make("asset", a.localIdentifier) }
  static func albumID(_ c: PHAssetCollection) -> String { TypedID.make("album", c.localIdentifier) }

  /// Fetches assets by ID, including hidden assets.
  static func assets(_ ids: [String]) throws -> [String: PHAsset] {
    let natives = try ids.map { try TypedID.native($0, kind: "asset") }
    let opts = PHFetchOptions()
    opts.includeHiddenAssets = true
    var out: [String: PHAsset] = [:]
    PHAsset.fetchAssets(withLocalIdentifiers: natives, options: opts).enumerateObjects { a, _, _ in
      out[assetID(a)] = a
    }
    return out
  }

  static func asset(_ id: String) throws -> PHAsset {
    guard let a = try assets([id])[id] else { throw ToolError.notFound("photo \(id)") }
    return a
  }

  /// Requires all given IDs to exist, throwing NOT_FOUND with the missing list otherwise.
  static func requireAssets(_ ids: [String]) throws -> [PHAsset] {
    let found = try assets(ids)
    let missing = ids.filter { found[$0] == nil }
    if !missing.isEmpty {
      throw ToolError(.notFound, "Photos not found: \(missing.joined(separator: ", "))", details: ["missing": .array(missing.map { .string($0) })])
    }
    return ids.compactMap { found[$0] }
  }

  static func album(_ id: String) throws -> PHAssetCollection {
    let native = try TypedID.native(id, kind: "album")
    guard let c = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [native], options: nil).firstObject else {
      throw ToolError.notFound("album \(id)")
    }
    return c
  }

  static func memberIDs(_ c: PHAssetCollection) -> Set<String> {
    var s = Set<String>()
    let opts = PHFetchOptions()
    opts.includeHiddenAssets = true
    PHAsset.fetchAssets(in: c, options: opts).enumerateObjects { a, _, _ in s.insert(a.localIdentifier) }
    return s
  }

  /// Performs a PhotoKit library change block.
  static func change(_ what: String, _ block: @escaping () -> Void) async throws {
    do { try await library.performChanges(block) } catch { throw ToolError.app("Failed to \(what)", underlying: error) }
  }

  final class Box<T>: @unchecked Sendable {
    var value: T
    init(_ v: T) { value = v }
  }

  // MARK: - JSON

  static func albumKind(_ c: PHAssetCollection) -> String {
    switch c.assetCollectionType {
    case .smartAlbum: return "smart"
    case .album: return c.assetCollectionSubtype == .albumCloudShared ? "shared" : "album"
    default: return "other"
    }
  }

  static func albumJSON(_ c: PHAssetCollection, count: Int? = nil) -> JSON {
    JSON.obj([
      "id": albumID(c),
      "title": c.localizedTitle,
      "kind": albumKind(c),
      "count": count ?? PHAsset.fetchAssets(in: c, options: nil).count,
      "start": c.startDate,
      "end": c.endDate,
      "editable": c.canPerform(.addContent),
    ])
  }

  static func json(_ a: PHAsset) -> JSON {
    let loc = a.location.map { l in
      JSON.obj(["lat": l.coordinate.latitude, "lon": l.coordinate.longitude, "altitude": l.verticalAccuracy >= 0 ? l.altitude : nil])
    }
    let subs = PhotosModel.subtypes(a.mediaSubtypes)
    return JSON.obj([
      "id": assetID(a),
      "media_type": PhotosModel.mediaTypeName(a.mediaType),
      "subtypes": subs.isEmpty ? nil : subs,
      "created": a.creationDate,
      "modified": a.modificationDate,
      "width": a.pixelWidth,
      "height": a.pixelHeight,
      "duration": a.mediaType == .video ? a.duration : nil,
      "favorite": a.isFavorite,
      "hidden": a.isHidden,
      "edited": a.hasAdjustments,
      "burst_id": a.burstIdentifier,
      "location": loc,
    ])
  }

  /// Builds detailed asset JSON by adding filename, resources, containing albums, and EXIF to the summary fields.
  static func detail(_ a: PHAsset) -> (JSON, [String]) {
    var warnings: [String] = []
    let res = PHAssetResource.assetResources(for: a)
    let original = res.first { $0.type == .photo || $0.type == .video || $0.type == .audio }
    var albums: [JSON] = []
    PHAssetCollection.fetchAssetCollectionsContaining(a, with: .album, options: nil).enumerateObjects { c, _, _ in
      albums.append(JSON.obj(["id": albumID(c), "title": c.localizedTitle]))
    }
    var exif: JSON?
    if a.mediaType == .image {
      let opts = PHImageRequestOptions()
      opts.isSynchronous = true
      opts.isNetworkAccessAllowed = false
      opts.version = .original
      var data: Data?
      var inCloud = false
      PHImageManager.default().requestImageDataAndOrientation(for: a, options: opts) { d, _, _, info in
        data = d
        inCloud = (info?[PHImageResultIsInCloudKey] as? Bool) ?? false
      }
      if let data, let src = CGImageSourceCreateWithData(data as CFData, nil),
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any]
      {
        exif = PhotosModel.exif(props)
      } else {
        warnings.append("\(assetID(a)): original file is not available locally\(inCloud ? " (stored in iCloud)" : ""); EXIF was not read.")
      }
    }
    let item = json(a).merging([
      "filename": original.map { .string($0.originalFilename) },
      "resources": .array(
        res.map { JSON.obj(["type": PhotosModel.resourceTypeName($0.type), "filename": $0.originalFilename, "uti": $0.uniformTypeIdentifier]) }),
      "albums": .array(albums),
      "exif": exif,
    ])
    return (item, warnings)
  }

  // MARK: - Search

  struct Criteria {
    var mediaType: PHAssetMediaType?
    var subtypes: PHAssetMediaSubtype = []
    var start: Date?
    var end: Date?
    var favorite: Bool?
    var near: (lat: Double, lon: Double, radius: Double)?
    var ids: Set<String>?

    func matches(_ a: PHAsset) -> Bool {
      if let mediaType, a.mediaType != mediaType { return false }
      if !subtypes.isEmpty, a.mediaSubtypes.intersection(subtypes).isEmpty { return false }
      if start != nil || end != nil {
        guard let d = a.creationDate else { return false }
        if let start, d < start { return false }
        if let end, d >= end { return false }
      }
      if let favorite, a.isFavorite != favorite { return false }
      if let ids, !ids.contains(a.localIdentifier) { return false }
      if let near {
        guard let l = a.location else { return false }
        let d = PhotosModel.distance(lat1: near.lat, lon1: near.lon, lat2: l.coordinate.latitude, lon2: l.coordinate.longitude)
        if d > near.radius { return false }
      }
      return true
    }

    /// Builds `PHFetchOptions` for the criteria that PhotoKit can filter natively.
    var fetchOptions: PHFetchOptions {
      let o = PHFetchOptions()
      var preds: [NSPredicate] = []
      if let mediaType { preds.append(NSPredicate(format: "mediaType == %d", mediaType.rawValue)) }
      if let start { preds.append(NSPredicate(format: "creationDate >= %@", start as NSDate)) }
      if let end { preds.append(NSPredicate(format: "creationDate < %@", end as NSDate)) }
      if let favorite { preds.append(NSPredicate(format: "favorite == %@", NSNumber(value: favorite))) }
      if !preds.isEmpty { o.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: preds) }
      o.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
      return o
    }
  }

  static let queryLimit = 2000

  /// Runs semantic search (people, scenes, places, text) via Photos' AppleScript `search for`, returning local identifiers.
  static func semanticSearch(_ query: String, ctx: ToolContext) async throws -> (ids: Set<String>, truncated: Bool) {
    // Automation permission cannot be pre-checked when the target app is not running; execute directly so any permission error surfaces from the script.
    if let p = ctx.permissions, await p.status(of: .automation(photosBundle)) != "app_not_running" {
      try await ctx.require(.automation(photosBundle))
    }
    let script = """
      const Photos = Application("Photos");
      const found = Photos.search({for: \(Scripting.jsLiteral(query))});
      const n = Math.min(found.length, \(queryLimit + 1));
      const ids = [];
      for (let i = 0; i < n; i++) { ids.push(found[i].id()); }
      JSON.stringify(ids)
      """
    let result = try await Scripting.jxaJSON(script)
    let ids = (result.arrayValue ?? []).compactMap(\.stringValue)
    return (Set(ids.prefix(queryLimit)), ids.count > queryLimit)
  }

  // MARK: - Preview

  static func jpeg(_ image: NSImage, quality: Double = 0.85) throws -> (Data, Int, Int) {
    guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { throw ToolError.app("Failed to convert preview image") }
    let data = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
      throw ToolError.app("Failed to encode JPEG")
    }
    CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
    guard CGImageDestinationFinalize(dest) else { throw ToolError.app("Failed to encode JPEG") }
    return (data as Data, cg.width, cg.height)
  }

  // MARK: - photos_read

  static let read = ToolSpec(
    name: "photos_read", title: "Read Photos",
    description: "Photos & videos (preview returns image content).",
    group: "media", annotation: .R,
    params: [
      Param("include_smart", .boolean, "Default true"),
      Param("album_id", .string, "album:..."),
      Param("media_type", .enumeration(["photo", "video"])),
      Param("subtypes", .array(.enumeration(PhotosModel.subtypeEnum)), "Match any"),
      .range("date_range", "Captured [start, end)"),
      Param("favorite", .boolean),
      .place("near"),
      Param("radius_m", .number, "Meters for near (default 1000)", exclusiveMinimum: 0),
      Param("query", .string, "Semantic search (experimental, Photos automation, max \(queryLimit))"),
      .ids("asset:..."),
      .id("asset:..."),
      Param("max_pixels", .integer, "Default 1024", minimum: 64, maximum: 4096),
      Param("allow_network", .boolean, "Allow iCloud download"),
      .limit, .cursor,
    ],
    actions: [
      ActionSpec("albums", "List albums", optional: ["include_smart"], effect: .read, permissions: [.photos]) { args, _ in
        var items: [JSON] = []
        var user: [PHAssetCollection] = []
        PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil).enumerateObjects { c, _, _ in
          user.append(c)
        }
        user.sort { ($0.localizedTitle ?? "").localizedStandardCompare($1.localizedTitle ?? "") == .orderedAscending }
        items += user.map { albumJSON($0) }
        if try args.bool("include_smart") ?? true {
          PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: .any, options: nil).enumerateObjects { c, _, _ in
            let n = PHAsset.fetchAssets(in: c, options: nil).count
            if n > 0 { items.append(albumJSON(c, count: n)) }
          }
        }
        return .items(items)
      },
      ActionSpec(
        "search", "Search media",
        optional: [
          "album_id", "media_type", "subtypes", "date_range", "favorite", "near", "radius_m", "query", "limit", "cursor",
        ],
        effect: .read, permissions: [.photos],
        example: #"{"action":"search","media_type":"photo","subtypes":["screenshot"],"date_range":{"start":"2026-11-01"}}"#
      ) { args, ctx in
        var cr = Criteria()
        var warnings: [String] = []
        if let m = try args.string("media_type") { cr.mediaType = PhotosModel.mediaType(m) }
        if let s = try args.stringArray("subtypes") { cr.subtypes = try PhotosModel.subtypeMask(s) }
        if let r = try args.range("date_range") {
          cr.start = r.start?.date
          cr.end = r.end?.date
        }
        cr.favorite = try args.bool("favorite")
        if args.has("radius_m"), !args.has("near") { throw ToolError.invalid("radius_m requires near") }
        if let n = args["near"], !n.isNull {
          let place = try PlaceSpec.parse(n, field: "near")
          if place == .current { try await ctx.require(.location) }
          let g = try await Geo.resolve(place)
          let radius = try args.double("radius_m") ?? 1000
          guard radius > 0 else { throw ToolError.invalid("radius_m must be greater than 0") }
          cr.near = (g.lat, g.lon, radius)
        }
        let collection = try args.string("album_id").map(album)
        if let q = try args.string("query"), !q.trimmingCharacters(in: .whitespaces).isEmpty {
          guard ctx.config.experimental else {
            throw ToolError(
              .unsupported, "Semantic search via query is experimental and unverified", fix: "Set experimental = true in config to try it, or omit query")
          }
          let (ids, truncated) = try await semanticSearch(q, ctx: ctx)
          cr.ids = ids
          if truncated { warnings.append("Photos search returned more than \(queryLimit) results; filtering was applied only to the first \(queryLimit).") }
        }

        let p = try args.page()
        // Paginate directly by index when PhotoKit predicates handle all criteria
        let needsScan = !cr.subtypes.isEmpty || cr.near != nil || cr.ids != nil
        let opts = cr.fetchOptions
        let fetched: PHFetchResult<PHAsset>
        if let ids = cr.ids, collection == nil {
          fetched = PHAsset.fetchAssets(withLocalIdentifiers: Array(ids), options: opts)
        } else if let collection {
          fetched = PHAsset.fetchAssets(in: collection, options: opts)
        } else {
          fetched = PHAsset.fetchAssets(with: opts)
        }
        if !needsScan {
          let total = fetched.count
          guard p.offset < total else { return .items([], warnings: warnings) }
          let end = min(total, p.offset + p.limit)
          let page = fetched.objects(at: IndexSet(integersIn: p.offset..<end))
          return .items(page.map(json), next: end < total ? Pagination.encode(end) : nil, warnings: warnings)
        }
        var matched: [PHAsset] = []
        fetched.enumerateObjects { a, _, _ in if cr.matches(a) { matched.append(a) } }
        matched.sort { ($0.creationDate ?? .distantPast) > ($1.creationDate ?? .distantPast) }
        let (page, next) = Pagination.slice(matched, limit: p.limit, offset: p.offset)
        return .items(page.map(json), next: next, warnings: warnings)
      },
      ActionSpec(
        "get", "Metadata, EXIF & location", required: ["ids"], effect: .read, permissions: [.photos]
      ) { args, _ in
        let ids = try args.ids()
        let found = try assets(ids)
        var warnings: [String] = []
        let results = ids.map { id -> BatchResult in
          guard let a = found[id] else { return .failure(id, ToolError.notFound("photo \(id)")) }
          let (item, w) = detail(a)
          warnings += w
          return .success(id, item: item)
        }
        var r = ToolResult.results(results)
        if !warnings.isEmpty { r.structured = r.structured.merging(["warnings": .array(warnings.map { .string($0) })]) }
        return r
      },
      ActionSpec(
        "preview", "Preview image", required: ["id"], optional: ["max_pixels", "allow_network"], effect: .read,
        permissions: [.photos], example: #"{"action":"preview","id":"asset:…","max_pixels":768}"#
      ) { args, ctx in
        let id = try args.requiredString("id")
        let a = try asset(id)
        let maxPixels = try args.int("max_pixels") ?? 1024
        guard (64...4096).contains(maxPixels) else { throw ToolError.invalid("max_pixels must be between 64 and 4096") }
        let network = try args.bool("allow_network") ?? false
        let target = PhotosModel.fit(width: a.pixelWidth, height: a.pixelHeight, maxPixels: maxPixels)
        let opts = PHImageRequestOptions()
        opts.isSynchronous = true
        opts.deliveryMode = .highQualityFormat
        opts.resizeMode = .exact
        opts.isNetworkAccessAllowed = network
        if network { opts.progressHandler = { v, _, _, _ in ctx.progress(v, total: 1, message: "Downloading from iCloud") } }
        var image: NSImage?
        var info: [AnyHashable: Any]?
        PHImageManager.default().requestImage(
          for: a, targetSize: CGSize(width: target.width, height: target.height), contentMode: .aspectFit, options: opts
        ) { img, i in
          image = img
          info = i
        }
        let inCloud = (info?[PHImageResultIsInCloudKey] as? Bool) ?? false
        guard let image else {
          if inCloud && !network {
            throw ToolError(.unsupported, "This photo is stored in iCloud and has no local preview available", fix: "Pass allow_network: true to download it from iCloud")
          }
          throw ToolError.app("Failed to fetch preview", underlying: info?[PHImageErrorKey] as? Error)
        }
        let (data, w, h) = try jpeg(image)
        let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
        let item = JSON.obj([
          "id": id, "mime_type": "image/jpeg", "width": w, "height": h, "bytes": data.count,
          "source_width": a.pixelWidth, "source_height": a.pixelHeight, "scaled": w != a.pixelWidth || h != a.pixelHeight,
          "degraded": degraded ? true : nil, "media_type": PhotosModel.mediaTypeName(a.mediaType),
        ])
        var warnings: [String] = []
        if a.mediaType == .video { warnings.append("This asset is a video; the preview shows a single frame.") }
        if degraded || (inCloud && max(w, h) < min(maxPixels, max(a.pixelWidth, a.pixelHeight))) {
          warnings.append("Only a smaller local version is available; pass allow_network: true for a higher-resolution preview.")
        }
        var r = ToolResult.item(item, warnings: warnings, summary: "Preview \(w)×\(h)")
        r.images = [.init(data: data, mimeType: "image/jpeg")]
        return r
      },
    ])

  // MARK: - photos_write

  static func resourceType(for url: URL) throws -> PHAssetResourceType {
    guard let t = UTType(filenameExtension: url.pathExtension) else { throw ToolError.invalid("Unrecognized file type: \(url.lastPathComponent)") }
    if t.conforms(to: .image) { return .photo }
    if t.conforms(to: .movie) || t.conforms(to: .video) { return .video }
    throw ToolError.invalid("Only image or video files can be imported: \(url.lastPathComponent)")
  }

  /// Writes an asset resource to `url` via a temporary file, replacing atomically when overwriting.
  static func export(_ r: PHAssetResource, to url: URL, overwrite: Bool, ctx: ToolContext) async throws -> Int {
    let dir = url.deletingLastPathComponent()
    let tmp = dir.appendingPathComponent(".mac-mcp-export-\(UUID().uuidString)-\(url.lastPathComponent)")
    let opts = PHAssetResourceRequestOptions()
    opts.isNetworkAccessAllowed = true
    opts.progressHandler = { v in ctx.progress(v, total: 1, message: "Exporting \(url.lastPathComponent)") }
    do {
      try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
        PHAssetResourceManager.default().writeData(for: r, toFile: tmp, options: opts) { err in
          if let err { c.resume(throwing: err) } else { c.resume() }
        }
      }
    } catch {
      try? FileManager.default.removeItem(at: tmp)
      throw ToolError.app("Failed to export \(r.originalFilename)", underlying: error)
    }
    let fm = FileManager.default
    do {
      if fm.fileExists(atPath: url.path) {
        guard overwrite else {
          try? fm.removeItem(at: tmp)
          throw ToolError(.conflict, "File already exists: \(url.path)", fix: "Pass overwrite: true or choose another directory")
        }
        _ = try fm.replaceItemAt(url, withItemAt: tmp)
      } else {
        try fm.moveItem(at: tmp, to: url)
      }
    } catch let e as ToolError {
      throw e
    } catch {
      try? fm.removeItem(at: tmp)
      throw ToolError.app("Failed to write \(url.path)", underlying: error)
    }
    let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
    return size
  }

  static let write = ToolSpec(
    name: "photos_write", title: "Write Photos",
    description: "Modify Photos library (deletion unsupported).",
    group: "media", annotation: .W,
    params: [
      Param("paths", .array(.string), "Image/video paths", minItems: 1, maxItems: 100),
      Param("album_id", .string, "album:..."),
      .ids("asset:..."),
      Param("dest_dir", .string, "Existing export dir"),
      Param("version", .enumeration(["current", "original"]), "Default current"),
      Param("overwrite", .boolean),
      Param("favorite", .boolean),
      Param("hidden", .boolean),
      Param("title", .string),
      Param("add_ids", .array(.string), "asset:... (add+remove <= 100)", maxItems: 100),
      Param("remove_ids", .array(.string), "asset:... from album only (add+remove <= 100)", maxItems: 100),
      .requestID,
    ],
    actions: [
      ActionSpec(
        "import", "Import files", required: ["paths"], optional: ["album_id", "request_id"], effect: .create,
        permissions: [.photos], example: #"{"action":"import","paths":["~/Downloads/a.jpg"]}"#
      ) { args, ctx in
        try await ctx.idempotent(args) {
          let paths = try args.ids("paths")
          let urls = try Paths.resolveAll(paths, config: ctx.config)
          let types = try urls.map(resourceType)
          let target = try args.string("album_id").map(album)
          if let target, !target.canPerform(.addContent) { throw ToolError.unsupported("Album \"\(target.localizedTitle ?? "")\" does not allow adding photos") }
          var results: [BatchResult] = []
          for (i, url) in urls.enumerated() {
            ctx.progress(Double(i), total: Double(urls.count), message: url.lastPathComponent)
            let placeholder = Box<String?>(nil)
            do {
              try await change("import \(url.lastPathComponent)") {
                let req = PHAssetCreationRequest.forAsset()
                let o = PHAssetResourceCreationOptions()
                o.originalFilename = url.lastPathComponent
                req.addResource(with: types[i], fileURL: url, options: o)
                if let ph = req.placeholderForCreatedAsset {
                  placeholder.value = ph.localIdentifier
                  if let target { PHAssetCollectionChangeRequest(for: target)?.addAssets([ph] as NSArray) }
                }
              }
              guard let native = placeholder.value else { throw ToolError.app("Failed to obtain the new photo's ID after import") }
              let id = TypedID.make("asset", native)
              let back = try? asset(id)
              results.append(.success(paths[i], item: JSON.obj(["id": id, "verified": back != nil, "path": url.path])))
            } catch { results.append(.failure(paths[i], error)) }
          }
          return .results(results)
        }
      },
      ActionSpec(
        "export", "Export to dir", required: ["ids", "dest_dir"], optional: ["version", "overwrite"], effect: .create,
        permissions: [.photos], example: #"{"action":"export","ids":["asset:…"],"dest_dir":"~/Downloads"}"#
      ) { args, ctx in
        let ids = try args.ids()
        let dir = try Paths.outputDirectory(try args.requiredString("dest_dir"), config: ctx.config)
        let version = try args.string("version") ?? "current"
        let overwrite = try args.bool("overwrite") ?? false
        let found = try assets(ids)
        var used = Set<String>()
        var results: [BatchResult] = []
        var files: [JSON] = []
        for (i, id) in ids.enumerated() {
          ctx.progress(Double(i), total: Double(ids.count), message: id)
          guard let a = found[id] else {
            results.append(.failure(id, ToolError.notFound("photo \(id)")))
            continue
          }
          let res = PHAssetResource.assetResources(for: a)
          let all = res.map { PhotosModel.Resource(type: $0.type, filename: $0.originalFilename) }
          let chosen = PhotosModel.select(all, version: version)
          if chosen.isEmpty {
            results.append(.failure(id, ToolError.unsupported("This item has no exportable resources")))
            continue
          }
          var mine: [JSON] = []
          var failure: Error?
          for c in chosen {
            guard let r = res.first(where: { $0.type == c.type && $0.originalFilename == c.filename }) else { continue }
            let name = PhotosModel.exportName(for: c, all: all, used: &used)
            do {
              let url = try Paths.outputFile(in: dir, name: name, overwrite: overwrite)
              let size = try await export(r, to: url, overwrite: overwrite, ctx: ctx)
              let f = JSON.obj(["id": id, "path": url.path, "resource": PhotosModel.resourceTypeName(r.type), "bytes": size])
              mine.append(f)
              files.append(f)
            } catch {
              failure = error
              break
            }
          }
          if let failure { results.append(.failure(id, failure)) } else { results.append(.success(id, item: ["files": .array(mine)])) }
        }
        var r = ToolResult.results(results, summary: "Exported \(files.count) file\(files.count == 1 ? "" : "s") to \(dir.path)")
        r.structured = r.structured.merging(["files": .array(files)])
        return r
      },
      ActionSpec(
        "update", "Set favorite/hidden", required: ["ids", "favorite|hidden"], effect: .modify, permissions: [.photos],
        example: #"{"action":"update","ids":["asset:…"],"favorite":true}"#
      ) { args, _ in
        let ids = try args.ids()
        let favorite = try args.bool("favorite")
        let hidden = try args.bool("hidden")
        let found = try assets(ids)
        let targets = ids.compactMap { found[$0] }
        if !targets.isEmpty {
          try await change("update photos") {
            for a in targets {
              let req = PHAssetChangeRequest(for: a)
              if let favorite { req.isFavorite = favorite }
              if let hidden { req.isHidden = hidden }
            }
          }
        }
        let after = (try? assets(ids)) ?? [:]
        let results = ids.map { id -> BatchResult in
          guard found[id] != nil else { return .failure(id, ToolError.notFound("photo \(id)")) }
          guard let b = after[id] else { return .failure(id, ToolError.app("Could not read back the photo after updating")) }
          let ok = (favorite.map { b.isFavorite == $0 } ?? true) && (hidden.map { b.isHidden == $0 } ?? true)
          return .success(id, item: JSON.obj(["favorite": b.isFavorite, "hidden": b.isHidden, "verified": ok]))
        }
        return .results(results)
      },
      ActionSpec("album_create", "Create album", required: ["title"], effect: .create, permissions: [.photos]) { args, _ in
        let title = try args.requiredString("title")
        let placeholder = Box<String?>(nil)
        try await change("create album") {
          placeholder.value = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: title)
            .placeholderForCreatedAssetCollection.localIdentifier
        }
        guard let native = placeholder.value else { throw ToolError.app("Failed to obtain the new album's ID after creation") }
        let back = try? album(TypedID.make("album", native))
        let item = back.map { albumJSON($0) } ?? JSON.obj(["id": TypedID.make("album", native), "title": title])
        return .write(item, applied: ["title"], verified: back?.localizedTitle == title, summary: "Created album \"\(title)\"")
      },
      ActionSpec(
        "album_update", "Edit album", required: ["album_id", "title|add_ids|remove_ids"], effect: .modify,
        permissions: [.photos], example: #"{"action":"album_update","album_id":"album:…","add_ids":["asset:…"]}"#
      ) { args, _ in
        let c = try album(try args.requiredString("album_id"))
        let title = try args.string("title")
        let addIDs = try args.stringArray("add_ids") ?? []
        let removeIDs = try args.stringArray("remove_ids") ?? []
        if addIDs.count + removeIDs.count > 100 { throw ToolError.invalid("Combined count of add_ids and remove_ids cannot exceed 100 per call") }
        if !Set(addIDs).isDisjoint(with: removeIDs) { throw ToolError.invalid("The same photo cannot be in both add_ids and remove_ids") }
        if let title, title.isEmpty { throw ToolError.invalid("title cannot be empty") }
        let name = c.localizedTitle ?? ""
        if title != nil, !c.canPerform(.rename) { throw ToolError.unsupported("Album \"\(name)\" cannot be renamed") }
        if !addIDs.isEmpty, !c.canPerform(.addContent) { throw ToolError.unsupported("Album \"\(name)\" does not allow adding photos") }
        if !removeIDs.isEmpty, !c.canPerform(.removeContent) { throw ToolError.unsupported("Album \"\(name)\" does not allow removing photos") }
        let add = try requireAssets(addIDs)
        let remove = try requireAssets(removeIDs)
        try await change("update album") {
          guard let req = PHAssetCollectionChangeRequest(for: c) else { return }
          if let title { req.title = title }
          if !add.isEmpty { req.addAssets(add as NSArray) }
          if !remove.isEmpty { req.removeAssets(remove as NSArray) }
        }
        let back = try album(albumID(c))
        let members = memberIDs(back)
        var applied: [String] = []
        if title != nil { applied.append("title") }
        if !add.isEmpty { applied.append("add_ids") }
        if !remove.isEmpty { applied.append("remove_ids") }
        let verified =
          (title.map { back.localizedTitle == $0 } ?? true) && add.allSatisfy { members.contains($0.localIdentifier) }
          && remove.allSatisfy { !members.contains($0.localIdentifier) }
        return .write(
          albumJSON(back), applied: applied, verified: verified,
          summary: "Updated album \"\(back.localizedTitle ?? "")\": added \(add.count), removed \(remove.count)")
      },
    ])
}
