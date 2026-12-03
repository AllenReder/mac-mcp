import Foundation

/// Tool result. `structured` populates structuredContent; `content` carries the summary and serialized JSON.
public struct ToolResult: Sendable {
  public var structured: JSON
  public var summary: String?
  public var images: [Image]
  public var isError = false

  public struct Image: Sendable {
    public let data: Data
    public let mimeType: String
    public init(data: Data, mimeType: String) {
      self.data = data
      self.mimeType = mimeType
    }
  }

  public init(_ structured: JSON, summary: String? = nil, images: [Image] = []) {
    self.structured = structured
    self.summary = summary
    self.images = images
  }

  /// List query result: `{items, next_cursor?, warnings?}`.
  public static func items(_ items: [JSON], next: String? = nil, warnings: [String] = [], summary: String? = nil)
    -> ToolResult
  {
    var o: [String: JSON] = ["items": .array(items)]
    if let next { o["next_cursor"] = .string(next) }
    if !warnings.isEmpty { o["warnings"] = .array(warnings.map { .string($0) }) }
    return ToolResult(
      .object(o),
      summary: summary ?? "\(items.count) \(items.count == 1 ? "item" : "items")" + (next != nil ? " (more available)" : ""))
  }

  /// Single-item detail result: `{item, warnings?}`.
  public static func item(_ item: JSON, warnings: [String] = [], summary: String? = nil) -> ToolResult {
    var o: [String: JSON] = ["item": item]
    if !warnings.isEmpty { o["warnings"] = .array(warnings.map { .string($0) }) }
    return ToolResult(.object(o), summary: summary)
  }

  /// Write operation result: `{item, applied_fields, verified, warnings?}`.
  public static func write(
    _ item: JSON, applied: [String], verified: Bool, warnings: [String] = [],
    summary: String? = nil
  ) -> ToolResult {
    var o: [String: JSON] = [
      "item": item,
      "applied_fields": .array(applied.sorted().map { .string($0) }),
      "verified": .bool(verified),
    ]
    if !warnings.isEmpty { o["warnings"] = .array(warnings.map { .string($0) }) }
    return ToolResult(.object(o), summary: summary)
  }

  /// Batch operation result: `{results: [{id, ok, error?, item?}]}`.
  public static func results(_ results: [BatchResult], summary: String? = nil) -> ToolResult {
    let ok = results.filter { $0.ok }.count
    return ToolResult(
      ["results": .array(results.map { $0.json })],
      summary: summary ?? "\(ok) succeeded, \(results.count - ok) failed")
  }

  /// Appends warnings to an existing result.
  public func withWarnings(_ warnings: [String]) -> ToolResult {
    guard !warnings.isEmpty, case .object(var o) = structured else { return self }
    let old = o["warnings"]?.arrayValue ?? []
    o["warnings"] = .array(old + warnings.map { .string($0) })
    var r = self
    r.structured = .object(o)
    return r
  }

  /// Receipt result (e.g. for send operations): `{receipt}`.
  public static func receipt(_ receipt: JSON, summary: String? = nil) -> ToolResult {
    ToolResult(["receipt": receipt], summary: summary)
  }
}

public struct BatchResult: Sendable {
  public let id: String
  public let ok: Bool
  public let error: ToolError?
  public let item: JSON?

  public static func success(_ id: String, item: JSON? = nil) -> BatchResult {
    BatchResult(id: id, ok: true, error: nil, item: item)
  }
  public static func failure(_ id: String, _ error: Error) -> BatchResult {
    BatchResult(id: id, ok: false, error: error.asToolError, item: nil)
  }

  public var json: JSON {
    JSON.obj(["id": id, "ok": ok, "error": error?.json, "item": item])
  }
}

/// Idempotency cache for write operations: returns the initial result for repeated calls with the same tool and request_id within 24 hours.
public actor IdempotencyCache {
  public static let shared = IdempotencyCache()

  public nonisolated static func key(tool: String, action: String, requestID: String) -> String {
    "\(tool).\(action).\(requestID)"
  }
  private var entries: [String: (Date, ToolResult)] = [:]

  public func lookup(_ key: String) -> ToolResult? {
    prune()
    return entries[key]?.1
  }

  public func store(_ key: String, _ result: ToolResult) {
    entries[key] = (Date(), result)
  }

  private func prune() {
    let cutoff = Date().addingTimeInterval(-24 * 3600)
    entries = entries.filter { $0.value.0 > cutoff }
  }
}
