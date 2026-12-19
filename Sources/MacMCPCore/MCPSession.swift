import Foundation

/// Loads configuration and reloads it whenever the file changes.
public final class ConfigProvider: @unchecked Sendable {
  private let lock = NSLock()
  private var config: Config
  private var mtime: Date?
  private let path: String
  private let validator: (@Sendable (Config) throws -> Void)?
  private let log: (@Sendable (String) -> Void)?
  private var _lastError: String?

  public var lastError: String? {
    lock.lock()
    defer { lock.unlock() }
    return _lastError
  }

  public init(
    path: String = Config.path,
    validate: (@Sendable (Config) throws -> Void)? = nil,
    log: (@Sendable (String) -> Void)? = nil
  ) {
    self.path = path
    self.validator = validate
    self.log = log
    self.config = Config()
    _ = reloadIfChanged()
  }

  public var current: Config {
    lock.lock()
    defer { lock.unlock() }
    return config
  }

  /// Retain previous app settings on errors, but revoke filesystem grants immediately.
  @discardableResult
  public func reloadIfChanged() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    let m = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    if m == mtime { return false }
    mtime = m
    do {
      let loaded = try Config.load(from: path)
      try validator?(loaded)
      config = loaded
      _lastError = nil
      return true
    } catch {
      let msg = (error as? ToolError)?.message ?? error.localizedDescription
      _lastError = msg
      log?("Failed to load config \(path): \(msg)")
      let revoked = config.filesystem.canRead
      config.filesystem = FilesystemConfig()
      return revoked
    }
  }
}

/// Writes newline-delimited JSON-RPC messages.
actor LineWriter {
  private let handle: FileHandle
  private var broken = false

  init(_ handle: FileHandle) { self.handle = handle }

  func send(_ message: JSON) {
    guard !broken else { return }
    var data = message.data()
    data.append(0x0A)
    do { try handle.write(contentsOf: data) } catch { broken = true }
  }
}

/// Reads newline-delimited lines from a file descriptor on a blocking background thread.
final class LineReader: @unchecked Sendable {
  let stream: AsyncStream<Data>

  init(fd: Int32) {
    var cont: AsyncStream<Data>.Continuation!
    stream = AsyncStream { cont = $0 }
    let c = cont!
    let thread = Thread {
      var buffer = Data()
      var chunk = [UInt8](repeating: 0, count: 65536)
      while true {
        let n = read(fd, &chunk, chunk.count)
        if n <= 0 { break }
        buffer.append(contentsOf: chunk[0..<n])
        while let nl = buffer.firstIndex(of: 0x0A) {
          let line = buffer[buffer.startIndex..<nl]
          buffer.removeSubrange(buffer.startIndex...nl)
          if !line.isEmpty { c.yield(Data(line)) }
        }
      }
      if !buffer.isEmpty { c.yield(buffer) }
      c.finish()
    }
    thread.name = "mac-mcp.reader"
    thread.start()
  }
}

/// A single MCP session over stdio or a Unix socket connection.
public final class MCPSession: @unchecked Sendable {
  public static let supportedVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

  private let reader: LineReader
  private let writer: LineWriter
  private let registry: ToolRegistry
  private let configProvider: ConfigProvider
  private let permissions: PermissionChecking?
  private let localConfirmer: Confirmer?
  private let serverVersion: String
  private let instructions: String
  private let log: @Sendable (String) -> Void

  private let lock = NSLock()
  private var clientSupportsElicitation = false
  private var clientName = "unknown"
  private var initialized = false
  private var running: [String: Task<Void, Never>] = [:]
  private var pending: [String: CheckedContinuation<JSON, Never>] = [:]
  private var nextServerID = 1

  public init(
    inputFD: Int32, output: FileHandle, registry: ToolRegistry, configProvider: ConfigProvider,
    permissions: PermissionChecking?, localConfirmer: Confirmer?, serverVersion: String, instructions: String,
    log: @escaping @Sendable (String) -> Void
  ) {
    self.reader = LineReader(fd: inputFD)
    self.writer = LineWriter(output)
    self.registry = registry
    self.configProvider = configProvider
    self.permissions = permissions
    self.localConfirmer = localConfirmer
    self.serverVersion = serverVersion
    self.instructions = instructions
    self.log = log
  }

  /// Processes incoming messages until EOF.
  public func run() async {
    for await line in reader.stream {
      let message: JSON
      do {
        message = try JSON.parse(line)
      } catch {
        await writer.send(["jsonrpc": "2.0", "id": nil, "error": ["code": -32700, "message": "Parse error"]])
        continue
      }
      await handle(message)
    }
    let (tasks, waits) = lock.withLock { () -> ([Task<Void, Never>], [CheckedContinuation<JSON, Never>]) in
      let w = Array(pending.values)
      pending.removeAll()
      return (Array(running.values), w)
    }
    tasks.forEach { $0.cancel() }
    for w in waits { w.resume(returning: ["error": ["code": -32000, "message": "session closed"]]) }
  }

  private func idKey(_ id: JSON) -> String { id.encoded() }

  private func handle(_ message: JSON) async {
    let method = message["method"]?.stringValue
    let id = message["id"]
    if method == nil, let id {
      // Response to a server-initiated request
      let c = lock.withLock { pending.removeValue(forKey: idKey(id)) }
      c?.resume(returning: message)
      return
    }
    guard let method else { return }
    let params = message["params"]?.objectValue ?? [:]

    if id == nil {
      switch method {
      case "notifications/initialized":
        lock.withLock { initialized = true }
      case "notifications/cancelled":
        if let rid = params["requestId"] {
          let t = lock.withLock { running[idKey(rid)] }
          t?.cancel()
        }
      default: break
      }
      return
    }
    let rid = id!

    let changed = configProvider.reloadIfChanged()
    switch method {
    case "initialize":
      let requested = params["protocolVersion"]?.stringValue ?? Self.supportedVersions[0]
      let version = Self.supportedVersions.contains(requested) ? requested : Self.supportedVersions[0]
      lock.withLock {
        clientSupportsElicitation = params["capabilities"]?["elicitation"] != nil
        clientName = params["clientInfo"]?["name"]?.stringValue ?? "unknown"
      }
      log("initialize from \(clientName), protocol \(version), elicitation=\(clientSupportsElicitation)")
      await reply(
        rid,
        [
          "protocolVersion": .string(version),
          "capabilities": ["tools": ["listChanged": true]],
          "serverInfo": ["name": "mac-mcp", "title": "mac-mcp", "version": .string(serverVersion)],
          "instructions": .string(instructions),
        ])
    case "ping":
      await reply(rid, [:])
    case "tools/list":
      await reply(rid, ["tools": registry.listJSON(config: configProvider.current)])
    case "tools/call":
      let task = Task { [weak self] in
        guard let self else { return }
        await self.callTool(rid, params)
      }
      lock.withLock { running[idKey(rid)] = task }
    default:
      await writer.send([
        "jsonrpc": "2.0", "id": rid, "error": ["code": -32601, "message": .string("Method not found: \(method)")],
      ])
    }
    if changed {
      let ready = lock.withLock { initialized }
      if ready { await writer.send(["jsonrpc": "2.0", "method": "notifications/tools/list_changed"]) }
    }
  }

  private func reply(_ id: JSON, _ result: JSON) async {
    await writer.send(["jsonrpc": "2.0", "id": id, "result": result])
  }

  private func callTool(_ rid: JSON, _ params: [String: JSON]) async {
    defer {
      _ = lock.withLock { running.removeValue(forKey: idKey(rid)) }
    }
    guard let name = params["name"]?.stringValue else {
      await writer.send(["jsonrpc": "2.0", "id": rid, "error": ["code": -32602, "message": "Missing name"]])
      return
    }
    let arguments = params["arguments"]?.objectValue ?? [:]
    let progressToken = params["_meta"]?["progressToken"]
    let config = configProvider.current
    let start = Date()
    let result = await registry.call(name: name, arguments: arguments, config: config) { tool, action in
      ToolContext(
        config: config, toolName: tool.name, actionName: action.name,
        confirmer: SessionConfirmer(session: self), permissions: self.permissions,
        progress: progressToken.map { token in
          { [weak self] value, total, msg in
            guard let self else { return }
            Task {
              await self.writer.send([
                "jsonrpc": "2.0", "method": "notifications/progress",
                "params": JSON.obj(["progressToken": token, "progress": value, "total": total, "message": msg]),
              ])
            }
          }
        })
    }
    if Task.isCancelled { return }
    guard let result else {
      await writer.send(["jsonrpc": "2.0", "id": rid, "error": ["code": -32602, "message": .string("Unknown tool: \(name)")]])
      return
    }
    // A confirmation or a long search can outlive the grants used to start it.
    if name == "files_read" && !result.isError {
      if configProvider.reloadIfChanged(), lock.withLock({ initialized }) {
        await writer.send(["jsonrpc": "2.0", "method": "notifications/tools/list_changed"])
      }
      guard configProvider.current == config else {
        let error = ToolError(.permissionDenied, "Configuration changed during file access. Check the current grants.")
        await reply(rid, encode(ToolRegistry.errorResult(error)))
        return
      }
    }
    let action = arguments["action"]?.stringValue.map { ".\($0)" } ?? ""
    log(String(format: "call %@%@ %@ %.0fms", name, action, result.isError ? "error" : "ok", Date().timeIntervalSince(start) * 1000))
    await reply(rid, encode(result))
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

  // MARK: - Confirmation

  fileprivate func elicitConfirm(title: String, message: String) async -> ConfirmOutcome {
    let (supports, sid) = lock.withLock { () -> (Bool, String) in
      nextServerID += 1
      return (clientSupportsElicitation, "mac-mcp-\(nextServerID)")
    }
    if supports {
      let response: JSON = await withCheckedContinuation { c in
        lock.withLock { pending[idKey(.string(sid))] = c }
        Task {
          await writer.send([
            "jsonrpc": "2.0", "id": .string(sid), "method": "elicitation/create",
            "params": [
              "message": .string("\(title)\n\n\(message)"),
              "requestedSchema": [
                "type": "object",
                "properties": ["confirm": ["type": "boolean", "title": "Confirm execution", "default": false]],
                "required": ["confirm"],
              ],
            ],
          ])
        }
      }
      if let result = response["result"] {
        let accepted = result["action"]?.stringValue == "accept" && result["content"]?["confirm"]?.boolValue == true
        return accepted ? .accepted : .declined
      }
      log("elicitation failed: \(response["error"]?.encoded() ?? "?"), fallback to local")
    }
    if let local = localConfirmer { return await local.confirm(title: title, message: message) }
    return .unavailable
  }
}

/// Uses MCP elicitation first, falling back to a local confirmation dialog.
struct SessionConfirmer: Confirmer {
  weak var session: MCPSession?
  func confirm(title: String, message: String) async -> ConfirmOutcome {
    guard let session else { return .unavailable }
    return await session.elicitConfirm(title: title, message: message)
  }
}
