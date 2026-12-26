import Foundation
import Testing

@testable import MacMCPCore

private let testToken = String(repeating: "a", count: 32)

private func endpoint(
  _ args: [String] = [], token: String? = testToken, config: String? = nil
) throws -> StreamableHTTP {
  let tool = ToolSpec(
    name: "access_read", title: "Test", description: "Fixture", group: "core", annotation: .R, params: [],
    actions: [ActionSpec("", "Test", effect: .read) { _, _ in ToolResult(["value": 42]) }])
  let registry = ToolRegistry(tools: [tool])
  let provider = ConfigProvider(
    path: config ?? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path,
    filePolicy: try .http(configPath: config), validate: { try registry.validate(config: $0) })
  let service = MCPService(
    registry: registry, configProvider: provider,
    permissions: nil, serverVersion: "test", instructions: "Test", log: { _ in })
  return try StreamableHTTP(arguments: args, token: token, service: service, confirmer: nil)
}

@Test func httpRequiresAuthenticationAndExplicitBinding() throws {
  #expect(try endpoint().origin == "http://127.0.0.1:8765")
  #expect(try endpoint(["--host", "100.64.0.1", "--port", "9000"]).origin == "http://100.64.0.1:9000")
  #expect(throws: ToolError.self) { try endpoint(token: nil) }
  #expect(throws: ToolError.self) { try endpoint(token: "short") }
  for args in [["--host", "0.0.0.0"], ["--port", "0"], ["--port"], ["--token", "secret"]] {
    #expect(throws: ToolError.self) { try endpoint(args) }
  }
}

@Test func httpValidatesHeadersBeforeDispatch() throws {
  let server = try endpoint()
  typealias Status = StreamableHTTP.Status
  func length(_ extra: [String], method: String = "POST", path: String = "/mcp", auth: String = "Bearer \(testToken)") throws -> Int {
    let lines = ["\(method) \(path) HTTP/1.1", "Host: 127.0.0.1:8765", "authorization: \(auth)",
                 "Content-Type: application/json; charset=utf-8"] + extra
    return try server.bodyLength(Data(lines.joined(separator: "\r\n").utf8))
  }
  #expect(try length(["Content-Length: 10", "Origin: \(server.origin)"]) == 10)
  #expect(throws: Status.forbidden) { try length(["Origin: https://example.org"]) }
  #expect(try length(["Content-Length: 10", "Accept: application/json", "Accept: text/event-stream"],
                     auth: "bearer  \(testToken)") == 10)
  #expect(throws: Status.unauthorized) { try length([], auth: "Bearer \(testToken.uppercased())") }
  #expect(throws: Status.unauthorized) { try length([], auth: "Basic \(testToken)") }
  #expect(throws: Status.badRequest) { try length(["Authorization: Bearer \(testToken)"]) }
  #expect(throws: Status.notFound) { try length([], path: "/") }
  #expect(throws: Status.methodNotAllowed) { try length([], method: "GET") }
  #expect(throws: Status.methodNotAllowed) { try length([], method: "DELETE") }
  #expect(throws: Status.badRequest) { try length(["MCP-Protocol-Version: unsupported"]) }
  #expect(throws: Status.badRequest) { try length(["Content-Length: 1", "content-length: 2"]) }
  #expect(throws: Status.badRequest) { try length(["Transfer-Encoding: chunked", "Content-Length: 10"]) }
  #expect(throws: Status.tooLarge) { try length(["Content-Length: 4194305"]) }
}

private func post(_ server: StreamableHTTP, _ message: JSON) async throws -> JSON {
  let wire = await server.handle(message.data())
  let split = try #require(wire.range(of: Data("\r\n\r\n".utf8)))
  let body = wire[split.upperBound...]
  let head = String(decoding: wire[..<split.lowerBound], as: UTF8.self)
  #expect(head.contains("200 OK"))
  #expect(head.contains("Content-Length: \(body.count)"))
  #expect(head.contains("Content-Type: application/json"))
  return try JSON.parse(body)
}

@Test func statelessHTTPDispatchesToolsAndNotifications() async throws {
  let server = try endpoint()
  let hello = try await post(server, [
    "jsonrpc": "2.0", "id": 0, "method": "initialize",
    "params": ["protocolVersion": "2025-06-18", "capabilities": ["elicitation": [:]]],
  ])
  #expect(hello["result"]?["protocolVersion"] == "2025-06-18")
  #expect(hello["result"]?["capabilities"]?["tools"]?["listChanged"] == false)
  let notification: JSON = ["jsonrpc": "2.0", "method": "notifications/initialized"]
  #expect(await server.handle(notification.data()) == StreamableHTTP.Status.accepted.response())
  let list = try await post(server, ["jsonrpc": "2.0", "id": "a", "method": "tools/list"])
  #expect(list["result"]?["tools"]?.arrayValue?.first?["name"] == "access_read")
  let call: JSON = ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "access_read"]]
  let reply = try await post(server, call)
  #expect(reply["id"] == 2)
  #expect(reply["result"]?["structuredContent"]?["value"] == 42)
  for invalid in [JSON.array([call]), call.merging(["id": .null]), JSON.object(["method": "tools/call"])] {
    #expect(await server.handle(invalid.data()) == StreamableHTTP.Status.badRequest.response())
  }
}

@Test func httpRespectsToolPolicyAndRejectsInvalidConfig() async throws {
  let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: url) }
  let call: JSON = ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "access_read"]]
  try "[policy]\naccess_read = \"confirm\"".write(to: url, atomically: true, encoding: .utf8)
  let result = try await post(endpoint(config: url.path), call)
  #expect(result["result"]?["isError"] == true)
  try "tools = [\"unknown\"]".write(to: url, atomically: true, encoding: .utf8)
  let server = try endpoint(config: url.path)
  #expect(await server.handle(call.data()) == StreamableHTTP.Status.unavailable.response())
}

@Test func missingHTTPConfigCannotRestoreDefaultTools() async throws {
  let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: url) }
  let server = try endpoint(config: url.path)
  let list: JSON = ["jsonrpc": "2.0", "id": 1, "method": "tools/list"]
  let call: JSON = ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "access_read"]]
  #expect(await server.handle(list.data()) == StreamableHTTP.Status.unavailable.response())
  try "tools = []".write(to: url, atomically: true, encoding: .utf8)
  let result = try await post(server, list)
  #expect(result["result"]?["tools"] == .array([]))
  try FileManager.default.removeItem(at: url)
  #expect(await server.handle(call.data()) == StreamableHTTP.Status.unavailable.response())
  #expect(await server.handle(list.data()) == StreamableHTTP.Status.unavailable.response())
  try "tools = []".write(to: url, atomically: true, encoding: .utf8)
  let restored = try await post(server, list)
  #expect(restored["result"]?["tools"] == .array([]))
}

@Test func onlyHTTPKeepsAnInitiallyOptionalConfigRequiredAfterCreation() throws {
  let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let http = ConfigProvider(path: url.path, filePolicy: .optionalUntilCreated)
  let stdio = ConfigProvider(path: url.path)
  #expect(http.lastError == nil)
  try "tools = []".write(to: url, atomically: true, encoding: .utf8)
  #expect(http.reloadIfChanged())
  #expect(stdio.reloadIfChanged())
  try FileManager.default.removeItem(at: url)
  #expect(!http.reloadIfChanged())
  #expect(http.lastError != nil)
  #expect(http.current.tools.isEmpty)
  #expect(stdio.reloadIfChanged())
  #expect(stdio.current.tools == ["default"])
}

@Test func httpRejectsBlankConfigPaths() {
  for path in ["", "   ", "\t"] {
    #expect(throws: ToolError.self) { try endpoint(config: path) }
  }
}

@Test func httpChecksTheSymlinkTargetBeforeEachToolCall() async throws {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: dir) }
  let file = dir.appendingPathComponent("policy.toml")
  let link = dir.appendingPathComponent("config.toml")
  try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
  let server = try endpoint(config: link.path)
  let call: JSON = ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "access_read"]]
  #expect(await server.handle(call.data()) == StreamableHTTP.Status.unavailable.response())

  try "tools = [\"access_read\"]".write(to: file, atomically: true, encoding: .utf8)
  let allowed = try await post(server, call)
  #expect(allowed["result"]?["structuredContent"]?["value"] == 42)
  try "tools = []".write(to: file, atomically: true, encoding: .utf8)
  let denied = try await post(server, call)
  #expect(denied["result"]?["isError"] == true)
  try FileManager.default.removeItem(at: file)
  #expect(await server.handle(call.data()) == StreamableHTTP.Status.unavailable.response())
}
