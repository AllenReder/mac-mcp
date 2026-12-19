import Foundation
import ImageIO
import MacMCPCore
import PDFKit
import QuickLookThumbnailing
import UniformTypeIdentifiers
import Vision

/// Decoders see a bounded snapshot from the checked descriptor, never the requested pathname.
struct FileDocument {
  private let data: Data
  private let pdf: PDFDocument?
  private let ext: String
  private let deadline: ContinuousClock.Instant

  init(_ file: OpenedItem, ocr: Bool) throws {
    // Vision may need to initialize language models on the first call.
    deadline = ContinuousClock.now + .seconds(ocr ? 45 : 15)
    let size = file.entry.info.st_size
    guard !file.entry.directory, size > 0, size <= 32 * 1024 * 1024 else {
      throw ToolError.unsupported("Expected a nonempty document up to 32 MiB")
    }
    try Task.checkCancellation()
    var bytes = Data(count: Int(size))
    let count = bytes.withUnsafeMutableBytes { pread(file.fd, $0.baseAddress, $0.count, 0) }
    guard count == size else { throw ToolError.app("Cannot read the whole document") }
    try file.checkVersion()
    data = bytes
    ext = (file.entry.name as NSString).pathExtension.lowercased()
    if bytes.starts(with: "%PDF-".utf8) || ext == "pdf" {
      guard let doc = PDFDocument(data: bytes) else { throw ToolError.unsupported("Invalid PDF") }
      guard !doc.isLocked else { throw ToolError(.locked, "PDF requires a password") }
      guard doc.pageCount > 0 else { throw ToolError.unsupported("Empty PDF") }
      pdf = doc
    } else {
      pdf = nil
    }
  }

  static func run(_ args: Args, _ ctx: ToolContext) async throws -> ToolResult {
    let file = try FileAccess(ctx.config).openPath(args.requiredString("path"))
    let doc = try FileDocument(file, ocr: ctx.actionName == "ocr")
    let page = try args.int("page") ?? 1
    let count = try args.int("page_count") ?? 1
    let total = doc.pdf?.pageCount ?? 1
    guard page <= total, page + count - 1 <= total else { throw ToolError.invalid("Page range outside document") }
    let metadata = JSON.obj(["path": file.entry.path, "version": file.entry.version, "page_count": total])
    if ctx.actionName == "preview" {
      let size = try args.int("max_dimension") ?? 1024
      let image = try await doc.image(page: page, size: size, quickLook: true)
      let payload = NSMutableData()
      guard let encoder = CGImageDestinationCreateWithData(payload, UTType.jpeg.identifier as CFString, 1, nil) else {
        throw ToolError.app("JPEG encoder unavailable")
      }
      CGImageDestinationAddImage(encoder, image, [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
      guard CGImageDestinationFinalize(encoder), payload.length <= 4 * 1024 * 1024 else {
        throw ToolError.unsupported("Preview too large. Reduce max_dimension.")
      }
      try doc.checkDeadline()
      return ToolResult(
        metadata.merging(["page": .from(page), "width": .from(image.width), "height": .from(image.height)]),
        images: [.init(data: payload as Data, mimeType: "image/jpeg")])
    }
    guard doc.pdf?.allowsCopying != false else { throw ToolError(.permissionDenied, "PDF disallows text extraction") }
    var budget = 64 * 1024
    var output: [JSON] = []
    var truncated = false
    for number in page..<(page + count) {
      try doc.checkDeadline()
      let text: String
      if ctx.actionName == "ocr" {
        let image = try await doc.image(page: number, size: 2048, quickLook: false)
        text = try await doc.recognize(image, languages: args.stringArray("languages"))
      } else {
        guard let pdf = doc.pdf, let p = pdf.page(at: number - 1) else { throw ToolError.unsupported("Extract requires a PDF") }
        text = p.string ?? ""
      }
      try doc.checkDeadline()
      var bytes = text.utf8.prefix(budget)
      if bytes.count < text.utf8.count {
        truncated = true
        while !bytes.isEmpty && String(bytes: bytes, encoding: .utf8) == nil { bytes = bytes.dropLast() }
      }
      output.append(.obj(["page": number, "text": String(decoding: bytes, as: UTF8.self)]))
      budget -= bytes.count
      ctx.progress(Double(output.count), total: Double(count))
      if truncated || budget == 0 {
        truncated = truncated || output.count < count
        break
      }
    }
    return ToolResult(metadata.merging(["pages": .array(output), "truncated": .bool(truncated)]))
  }

  private func checkDeadline() throws {
    try Task.checkCancellation()
    guard ContinuousClock.now < deadline else { throw ToolError(.timeout, "Document processing timed out") }
  }

  private func image(page: Int, size: Int, quickLook: Bool) async throws -> CGImage {
    try checkDeadline()
    if let pdf {
      guard let ref = pdf.page(at: page - 1)?.pageRef else { throw ToolError.unsupported("Invalid PDF page") }
      let bounds = ref.getBoxRect(.cropBox)
      let rotated = ref.rotationAngle % 180 != 0
      let w = rotated ? bounds.height : bounds.width
      let h = rotated ? bounds.width : bounds.height
      guard w.isFinite, h.isFinite, w >= 1, h >= 1 else { throw ToolError.unsupported("Invalid page bounds") }
      let factor = CGFloat(size) / max(w, h)
      let width = max(1, Int(w * factor))
      let height = max(1, Int(h * factor))
      guard
        let context = CGContext(
          data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
      else {
        throw ToolError.app("Cannot allocate page preview")
      }
      let rect = CGRect(x: 0, y: 0, width: width, height: height)
      context.setFillColor(gray: 1, alpha: 1)
      context.fill(rect)
      context.concatenate(ref.getDrawingTransform(.cropBox, rect: rect, rotate: 0, preserveAspectRatio: true))
      context.drawPDFPage(ref)
      guard let image = context.makeImage() else { throw ToolError.app("Cannot render PDF page") }
      return image
    }
    if let source = CGImageSourceCreateWithData(data as CFData, nil),
      let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let width = props[kCGImagePropertyPixelWidth] as? Int, let height = props[kCGImagePropertyPixelHeight] as? Int
    {
      guard width > 0, height > 0, width <= 40_000_000 / height else { throw ToolError.unsupported("Image exceeds 40 megapixels") }
      let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: size,
        kCGImageSourceCreateThumbnailWithTransform: true,
      ]
      guard let result = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
        throw ToolError.unsupported("Invalid image")
      }
      return result
    }
    guard quickLook, ["txt", "md", "rtf", "docx", "pptx", "xlsx"].contains(ext) else {
      throw ToolError.unsupported("Unsupported document or image")
    }
    return try await thumbnail(size)
  }

  private func thumbnail(_ size: Int) async throws -> CGImage {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(".mac-mcp-stage-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("document." + ext)
    try data.write(to: url, options: .withoutOverwriting)
    let request = QLThumbnailGenerator.Request(
      fileAt: url, size: CGSize(width: size, height: size), scale: 1, representationTypes: .thumbnail)
    let timeout = Task {
      try await Task.sleep(for: .seconds(5))
      QLThumbnailGenerator.shared.cancel(request)
    }
    defer { timeout.cancel() }
    do {
      let result = try await withTaskCancellationHandler {
        try await QLThumbnailGenerator.shared.generateBestRepresentation(for: request)
      } onCancel: {
        QLThumbnailGenerator.shared.cancel(request)
      }
      guard result.cgImage.width <= size, result.cgImage.height <= size else { throw ToolError.unsupported("Thumbnail too large") }
      return result.cgImage
    } catch {
      try Task.checkCancellation()
      throw ToolError.unsupported("Quick Look could not generate a thumbnail")
    }
  }

  private func recognize(_ image: CGImage, languages: [String]?) async throws -> String {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    if let languages {
      let supported = try request.supportedRecognitionLanguages()
      guard languages.allSatisfy(supported.contains) else { throw ToolError.invalid("Unsupported OCR language") }
      request.recognitionLanguages = languages
    } else {
      request.automaticallyDetectsLanguage = true
    }
    let stop = Task {
      try await Task.sleep(until: deadline, clock: .continuous)
      request.cancel()
    }
    defer { stop.cancel() }
    return try await withTaskCancellationHandler {
      do { try VNImageRequestHandler(cgImage: image).perform([request]) } catch {
        try checkDeadline()
        throw ToolError.app("Vision could not recognize text")
      }
      return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    } onCancel: {
      request.cancel()
    }
  }
}
