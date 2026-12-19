import CoreText
import Foundation
import ImageIO
import PDFKit
import Testing
import UniformTypeIdentifiers

@testable import MacMCPCore
@testable import MacMCPDomains

private final class Documents {
  let folder: URL
  let config: Config
  init() throws {
    folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    config = try Config.parse(
      """
      tools = ["files"]
      [filesystem]
      enabled = true
      read_roots = ["\(folder.path)"]
      exclude = ["hidden*"]
      """)
  }
  deinit { try? FileManager.default.removeItem(at: folder) }

  func run(_ action: String, _ name: String, _ fields: [String: JSON] = [:]) async throws -> ToolResult {
    var args = fields
    args["path"] = .string(folder.appendingPathComponent(name).path)
    args["action"] = .string(action)
    let registry = ToolRegistry(tools: AllTools.make())
    let result = await registry.call(name: "files_read", arguments: args, config: config) { tool, a in
      ToolContext(config: config, toolName: tool.name, actionName: a.name, confirmer: nil, permissions: nil, progress: nil)
    }
    return try #require(result)
  }

  func pdf() throws -> URL {
    let url = folder.appendingPathComponent("sample.pdf")
    var bounds = CGRect(x: 0, y: 0, width: 800, height: 300)
    let pdf = try #require(CGContext(url as CFURL, mediaBox: &bounds, nil))
    for text in ["Hello Apple", "Second page"] {
      pdf.beginPDFPage(nil)
      let font = CTFontCreateWithName("Helvetica" as CFString, 76, nil)
      let line = CTLineCreateWithAttributedString(
        NSAttributedString(
          string: text,
          attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font
          ]))
      pdf.textPosition = CGPoint(x: 60, y: 120)
      CTLineDraw(line, pdf)
      pdf.endPDFPage()
    }
    pdf.closePDF()
    return url
  }
}

@Test func filesPreviewAndExtractPDF() async throws {
  let f = try Documents()
  _ = try f.pdf()
  let extracted = try await f.run("extract", "sample.pdf", ["page": 2])
  let pages = try #require(extracted.structured["pages"]?.arrayValue)
  #expect(pages.count == 1 && pages.first?["text"]?.stringValue?.contains("Second page") == true)
  let preview = try await f.run("preview", "sample.pdf", ["max_dimension": 320])
  #expect(preview.structured["width"] == 320)
  #expect(preview.images.first?.mimeType == "image/jpeg")
  let jpeg = try #require(preview.images.first?.data)
  try jpeg.write(to: f.folder.appendingPathComponent("preview.jpg"))
  let resized = try await f.run("preview", "preview.jpg", ["max_dimension": 160])
  #expect(resized.structured["width"] == 160)
  let bad = try await f.run("extract", "sample.pdf", ["page": 2, "page_count": 2])
  #expect(bad.structured["error"]?["code"] == "INVALID_ARGUMENT")
}

@Test func filesRejectLockedLargeAndExcludedDocuments() async throws {
  let f = try Documents()
  let source = try f.pdf()
  let pdf = try #require(PDFDocument(url: source))
  let protected = f.folder.appendingPathComponent("locked.pdf")
  try #require(pdf.write(to: protected, withOptions: [.userPasswordOption: "fixture", .ownerPasswordOption: "test-owner"]))
  let locked = try await f.run("extract", "locked.pdf")
  #expect(locked.structured["error"]?["code"] == "LOCKED")
  try Data("bad".utf8).write(to: f.folder.appendingPathComponent("bad.pdf"))
  let invalid = try await f.run("preview", "bad.pdf")
  #expect(invalid.isError && invalid.images.isEmpty)
  try Data().write(to: f.folder.appendingPathComponent("large.png"))
  let handle = try FileHandle(forWritingTo: f.folder.appendingPathComponent("large.png"))
  try handle.truncate(atOffset: 33 * 1024 * 1024)
  try handle.close()
  let tooLarge = try await f.run("preview", "large.png")
  #expect(tooLarge.structured["error"]?["code"] == "UNSUPPORTED")
  try FileManager.default.copyItem(at: source, to: f.folder.appendingPathComponent("hidden.pdf"))
  for action in ["preview", "extract", "ocr"] {
    let denied = try await f.run(action, "hidden.pdf")
    #expect(denied.structured["error"]?["code"] == "PERMISSION_DENIED")
  }
}

@Test func filesOCRLanguageValidation() async throws {
  let f = try Documents()
  _ = try f.pdf()
  let result = try await f.run("ocr", "sample.pdf", ["languages": ["invalid-language"]])
  #expect(result.structured["error"]?["code"] == "INVALID_ARGUMENT")
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MAC_MCP_TEST_VISION"] == "1"))
func filesLocalVisionOCR() async throws {
  let f = try Documents()
  _ = try f.pdf()
  let result = try await f.run("ocr", "sample.pdf", ["page": 1, "languages": ["en-US", "zh-Hans"]])
  try #require(!result.isError, "\(result.structured.encoded())")
  let text = try #require(result.structured["pages"]?.arrayValue?.first?["text"]?.stringValue)
  #expect(text.lowercased().contains("hello"))
}
