import CryptoKit
import Foundation
import Network

/// Stateless Streamable HTTP. One POST gets one JSON reply, with no client-specific state.
public struct StreamableHTTP: Sendable {
  let host: IPv4Address
  let port: UInt16
  private let authorization: SHA256.Digest
  private let service: MCPService
  private let confirmer: Confirmer?

  public init(arguments: [String], token: String?, service: MCPService, confirmer: Confirmer?) throws {
    var host = IPv4Address.loopback
    var port: UInt16 = 8765
    var args = arguments.makeIterator()
    while let option = args.next() {
      switch option {
      case "--host":
        guard let value = args.next(), let ip = IPv4Address(value), ip != .any else {
          throw ToolError.invalid("--host requires a specific IPv4 address")
        }
        host = ip
      case "--port":
        guard let value = args.next(), let number = UInt16(value), number > 0 else {
          throw ToolError.invalid("--port must be between 1 and 65535")
        }
        port = number
      default:
        throw ToolError.invalid("Expected --host <IPv4> or --port <port>")
      }
    }
    guard let token, token.utf8.count >= 32, token.utf8.allSatisfy({ (33...126).contains($0) }) else {
      throw ToolError.invalid("Set MAC_MCP_HTTP_TOKEN to at least 32 random printable ASCII characters without spaces")
    }
    self.host = host
    self.port = port
    self.authorization = SHA256.hash(data: Data(token.utf8))
    self.service = service
    self.confirmer = confirmer
  }

  var origin: String { "http://\(host)" + (port == 80 ? "" : ":\(port)") }

  enum Status: String, Error {
    case ok = "200 OK", accepted = "202 Accepted"
    case badRequest = "400 Bad Request", unauthorized = "401 Unauthorized", forbidden = "403 Forbidden"
    case notFound = "404 Not Found", methodNotAllowed = "405 Method Not Allowed"
    case lengthRequired = "411 Length Required", tooLarge = "413 Content Too Large"
    case unsupported = "415 Unsupported Media Type", unavailable = "503 Service Unavailable"

    func response(_ body: Data = Data()) -> Data {
      var lines = ["HTTP/1.1 \(rawValue)", "Content-Length: \(body.count)", "Connection: close", "Cache-Control: no-store"]
      if self == .unauthorized { lines.append("WWW-Authenticate: Bearer") }
      if self == .methodNotAllowed { lines.append("Allow: POST") }
      if !body.isEmpty { lines.append("Content-Type: application/json") }
      return Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8) + body
    }
  }

  /// Accept a single length-delimited request per connection. Never interpret an ambiguous frame.
  func bodyLength(_ head: Data) throws -> Int {
    guard let text = String(data: head, encoding: .ascii) else { throw Status.badRequest }
    let lines = text.components(separatedBy: "\r\n")
    let request = lines[0].split(separator: " ")
    guard request.count == 3, request[2] == "HTTP/1.1" || request[2] == "HTTP/1.0" else {
      throw Status.badRequest
    }
    var headers = [String: String]()
    for line in lines.dropFirst() {
      guard let colon = line.firstIndex(of: ":"), colon != line.startIndex,
        line.utf8.allSatisfy({ $0 == 9 || (32...126).contains($0) })
      else { throw Status.badRequest }
      let key = line[..<colon].lowercased()
      // Accept can span multiple lines. The only response representation here is JSON.
      if key == "accept" { continue }
      guard !key.contains(where: \.isWhitespace), headers[key] == nil else { throw Status.badRequest }
      headers[key] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
    }
    if let supplied = headers["origin"], supplied != origin { throw Status.forbidden }
    guard request[1] == "/mcp" else { throw Status.notFound }
    guard let auth = headers["authorization"]?.split(separator: " "), auth.count == 2,
      auth[0].lowercased() == "bearer", SHA256.hash(data: Data(auth[1].utf8)) == authorization
    else {
      throw Status.unauthorized
    }
    guard request[0] == "POST" else { throw Status.methodNotAllowed }
    if let version = headers["mcp-protocol-version"], !MCPSession.supportedVersions.contains(version) {
      throw Status.badRequest
    }
    guard headers["content-type"]?.components(separatedBy: ";").first?.lowercased() == "application/json"
    else { throw Status.unsupported }
    guard headers["transfer-encoding"] == nil else { throw Status.badRequest }
    guard let raw = headers["content-length"] else { throw Status.lengthRequired }
    guard raw.allSatisfy(\.isNumber), let length = Int(raw), length > 0 else { throw Status.badRequest }
    guard length <= 4 * 1024 * 1024 else { throw Status.tooLarge }
    return length
  }

  func handle(_ body: Data) async -> Data {
    guard let message = try? JSON.parse(body), message["jsonrpc"] == "2.0",
      let method = message["method"]?.stringValue, message["result"] == nil, message["error"] == nil,
      message["params"] == nil || message["params"]?.objectValue != nil
    else { return Status.badRequest.response() }
    guard let id = message["id"] else {
      return method.hasPrefix("notifications/") ? Status.accepted.response() : Status.badRequest.response()
    }
    guard id.stringValue != nil || id.intValue != nil else { return Status.badRequest.response() }
    if method == "tools/call", let args = message["params"]?["arguments"], args.objectValue == nil {
      return Status.badRequest.response()
    }
    service.configProvider.reloadIfChanged()
    guard service.configProvider.lastError == nil else { return Status.unavailable.response() }
    let response = await service.response(
      id: id, method: method, params: message["params"]?.objectValue ?? [:],
      confirmer: confirmer, listChanged: false)
    return Status.ok.response(response.data())
  }

  public func run() async throws {
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(host), port: NWEndpoint.Port(rawValue: port)!)
    let listener = try NWListener(using: parameters)
    defer { listener.cancel() }
    let queue = DispatchQueue(label: "mac-mcp.http")
    let slots = DispatchSemaphore(value: 32)
    listener.newConnectionHandler = { connection in
      guard slots.wait(timeout: .now()) == .success else { connection.cancel(); return }
      connection.stateUpdateHandler = { [weak connection] state in
        switch state {
        case .failed: connection?.cancel()
        case .cancelled: slots.signal()
        default: break
        }
      }
      connection.start(queue: queue)
      HTTPRequest(connection, endpoint: self).start(on: queue)
    }
    try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
      listener.stateUpdateHandler = { state in
        switch state {
        case .ready: service.log("Streamable HTTP listening on \(origin)/mcp")
        case .failed(let error): done.resume(throwing: error)
        default: break
        }
      }
      listener.start(queue: queue)
    }
  }
}

/// Network callbacks and the read deadline run on the listener's serial queue.
private final class HTTPRequest {
  let connection: NWConnection
  let endpoint: StreamableHTTP
  var buffer = Data()
  var length: Int?
  var deadline: DispatchWorkItem?

  init(_ connection: NWConnection, endpoint: StreamableHTTP) {
    self.connection = connection
    self.endpoint = endpoint
  }

  func start(on queue: DispatchQueue) {
    let timeout = DispatchWorkItem { [weak self] in self?.connection.cancel() }
    deadline = timeout
    queue.asyncAfter(deadline: .now() + 15, execute: timeout)
    read()
  }

  private func read() {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [self] data, _, eof, error in
      guard let data, error == nil else { connection.cancel(); return }
      buffer.append(data)
      do {
        if length == nil {
          let end = buffer.range(of: Data("\r\n\r\n".utf8))
          guard (end?.lowerBound ?? buffer.count) <= 16384 else { throw StreamableHTTP.Status.tooLarge }
          if let end {
            length = try endpoint.bodyLength(buffer[..<end.lowerBound])
            buffer.removeSubrange(..<end.upperBound)
          }
        }
        if let length, buffer.count >= length {
          guard buffer.count == length else { throw StreamableHTTP.Status.badRequest }
          deadline?.cancel()
          Task { [endpoint, buffer, connection] in
            Self.send(await endpoint.handle(buffer), to: connection)
          }
        } else if eof {
          throw StreamableHTTP.Status.badRequest
        } else {
          read()
        }
      } catch {
        deadline?.cancel()
        Self.send(((error as? StreamableHTTP.Status) ?? .badRequest).response(), to: connection)
      }
    }
  }

  private static func send(_ response: Data, to connection: NWConnection) {
    let timeout = DispatchWorkItem { [weak connection] in connection?.cancel() }
    DispatchQueue.global().asyncAfter(deadline: .now() + 30, execute: timeout)
    connection.send(
      content: response, contentContext: .finalMessage, isComplete: true,
      completion: .contentProcessed { _ in
        timeout.cancel()
        connection.cancel()
      })
  }
}
