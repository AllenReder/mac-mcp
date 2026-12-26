import Foundation

/// Shared request handling. Transport-specific callbacks stay with the calling session.
public struct MCPService: Sendable {
  typealias Progress = @Sendable (Double, Double?, String?) -> Void

  private let registry: ToolRegistry
  let configProvider: ConfigProvider
  private let permissions: PermissionChecking?
  private let serverVersion: String
  private let instructions: String
  let log: @Sendable (String) -> Void

  public init(
    registry: ToolRegistry, configProvider: ConfigProvider, permissions: PermissionChecking?,
    serverVersion: String, instructions: String, log: @escaping @Sendable (String) -> Void
  ) {
    self.registry = registry
    self.configProvider = configProvider
    self.permissions = permissions
    self.serverVersion = serverVersion
    self.instructions = instructions
    self.log = log
  }

  func response(
    id: JSON, method: String, params: [String: JSON], confirmer: Confirmer?,
    progress: Progress? = nil, listChanged: Bool = true
  ) async -> JSON {
    func error(_ code: Int, _ message: String) -> JSON {
      ["jsonrpc": "2.0", "id": id, "error": ["code": .number(Double(code)), "message": .string(message)]]
    }

    let result: JSON
    switch method {
    case "initialize":
      let versions = MCPSession.supportedVersions
      let requested = params["protocolVersion"]?.stringValue ?? versions[0]
      let version = versions.contains(requested) ? requested : versions[0]
      log("initialize from \(params["clientInfo"]?["name"]?.stringValue ?? "unknown"), protocol \(version)")
      result = [
        "protocolVersion": .string(version),
        "capabilities": ["tools": ["listChanged": .bool(listChanged)]],
        "serverInfo": ["name": "mac-mcp", "title": "mac-mcp", "version": .string(serverVersion)],
        "instructions": .string(instructions),
      ]
    case "ping":
      result = [:]
    case "tools/list":
      result = ["tools": registry.listJSON(config: configProvider.current)]
    case "tools/call":
      guard let name = params["name"]?.stringValue else { return error(-32602, "Missing name") }
      let arguments = params["arguments"]?.objectValue ?? [:]
      let config = configProvider.current
      let start = Date()
      let output = await registry.call(name: name, arguments: arguments, config: config) { tool, action in
        ToolContext(
          config: config, toolName: tool.name, actionName: action.name,
          confirmer: confirmer, permissions: permissions, progress: progress)
      }
      guard let output else { return error(-32602, "Unknown tool: \(name)") }
      let action = arguments["action"]?.stringValue.map { ".\($0)" } ?? ""
      log(String(format: "call %@%@ %@ %.0fms", name, action, output.isError ? "error" : "ok", Date().timeIntervalSince(start) * 1000))
      result = encode(output)
    default:
      return error(-32601, "Method not found: \(method)")
    }
    return ["jsonrpc": "2.0", "id": id, "result": result]
  }

  private func encode(_ r: ToolResult) -> JSON {
    var text = r.structured.encoded()
    if let s = r.summary { text = s + "\n" + text }
    var content: [JSON] = [["type": "text", "text": .string(text)]]
    for img in r.images {
      content.append(["type": "image", "data": .string(img.data.base64EncodedString()), "mimeType": .string(img.mimeType)])
    }
    return ["content": .array(content), "structuredContent": r.structured, "isError": .bool(r.isError)]
  }
}
