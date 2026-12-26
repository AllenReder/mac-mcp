import Foundation

/// Loads configuration and reloads it whenever the file changes.
public final class ConfigProvider: @unchecked Sendable {
  private let lock = NSLock()
  private var config: Config
  private var mtime: Date?
  private let path: String
  public enum FilePolicy {
    case optional, optionalUntilCreated, required

    public static func http(configPath: String?) throws -> Self {
      guard let configPath else { return .optionalUntilCreated }
      guard !configPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        throw ToolError.invalid("MAC_MCP_CONFIG must not be empty for serve-http")
      }
      return .required
    }
  }

  private var filePolicy: FilePolicy
  private let validator: (@Sendable (Config) throws -> Void)?
  private let log: (@Sendable (String) -> Void)?
  private var _lastError: String?

  public var lastError: String? {
    lock.lock()
    defer { lock.unlock() }
    return _lastError
  }

  public init(
    path: String = Config.path, filePolicy: FilePolicy = .optional,
    validate: (@Sendable (Config) throws -> Void)? = nil,
    log: (@Sendable (String) -> Void)? = nil
  ) {
    self.path = path
    self.filePolicy = filePolicy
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

  /// Reloads the config if the file changed, returning true on a successful update. Retains the previous config on parse or validation failure, recording lastError and logging.
  @discardableResult
  public func reloadIfChanged() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    switch filePolicy {
    case .optional:
      let m = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
      if m == mtime { return false }
      mtime = m
    case .optionalUntilCreated:
      // Even a dangling symlink counts as a configured policy, never as permission to use defaults.
      var info = stat()
      if lstat(path, &info) != 0 && errno == ENOENT { return false }
      filePolicy = .required
    case .required:
      // Re-read HTTP permissions on every request. Symlink mtimes do not track their targets.
      break
    }
    do {
      let loaded = try Config.load(from: path, required: filePolicy == .required)
      try validator?(loaded)
      config = loaded
      _lastError = nil
      return true
    } catch {
      let msg = (error as? ToolError)?.message ?? error.localizedDescription
      if msg != _lastError { log?("Failed to load config \(path): \(msg)") }
      _lastError = msg
      return false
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
  private let service: MCPService
  private let localConfirmer: Confirmer?

  private let lock = NSLock()
  private var clientSupportsElicitation = false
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
    self.service = MCPService(
      registry: registry, configProvider: configProvider, permissions: permissions,
      serverVersion: serverVersion, instructions: instructions, log: log)
    self.localConfirmer = localConfirmer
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

    let changed = service.configProvider.reloadIfChanged()
    if method == "initialize" {
      lock.withLock { clientSupportsElicitation = params["capabilities"]?["elicitation"] != nil }
    }
    if method == "tools/call" {
      let key = idKey(rid)
      lock.withLock {
        running[key] = Task {
          defer { _ = lock.withLock { running.removeValue(forKey: key) } }
          let response = await service.response(
            id: rid, method: method, params: params, confirmer: SessionConfirmer(session: self),
            progress: progressSink(params["_meta"]?["progressToken"]))
          if !Task.isCancelled { await writer.send(response) }
        }
      }
    } else {
      await writer.send(await service.response(id: rid, method: method, params: params, confirmer: nil))
    }
    if changed {
      let ready = lock.withLock { initialized }
      if ready { await writer.send(["jsonrpc": "2.0", "method": "notifications/tools/list_changed"]) }
    }
  }

  private func progressSink(_ token: JSON?) -> MCPService.Progress? {
    guard let token else { return nil }
    return { [writer] value, total, msg in
      Task {
        await writer.send([
          "jsonrpc": "2.0", "method": "notifications/progress",
          "params": JSON.obj(["progressToken": token, "progress": value, "total": total, "message": msg]),
        ])
      }
    }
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
      service.log("elicitation failed: \(response["error"]?.encoded() ?? "?"), fallback to local")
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
