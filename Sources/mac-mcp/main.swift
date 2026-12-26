import AppKit
import Foundation
import MacMCPCore
import MacMCPDomains
import ServiceManagement

signal(SIGPIPE, SIG_IGN)
setvbuf(stdout, nil, _IOLBF, 0)

let usage = """
  mac-mcp — Local macOS MCP server

  Usage:
    mac-mcp                              MCP stdio entrypoint: connect to background agent, or run in-process if unavailable
    mac-mcp serve                        Run MCP over stdio in-process without connecting to the background agent
    mac-mcp serve-http [--host <IPv4>] [--port <port>]
                                         Streamable HTTP on 127.0.0.1:8765/mcp (requires MAC_MCP_HTTP_TOKEN)
    mac-mcp agent                        Background agent (launched by launchd)
    mac-mcp install                      Register background agent (must run from inside .app)
    mac-mcp uninstall                    Unregister background agent
    mac-mcp status                       Show background agent and config status
    mac-mcp tools [--all]                Print tools/list (--all: ignore config and list all)
    mac-mcp spec [--config <path>]       Print interface spec (required, optional, exclusive, effect, confirmation per action);
                                         tools_list follows the given config, or matches tools --all if omitted
    mac-mcp call <tool> [json] [--all]   Call a tool in-process (for development/debugging)
    mac-mcp request <domain> [target_app]  Request a system permission
    mac-mcp --version                    Print version
  """

let instructions = """
  mac-mcp provides access to macOS apps (Reminders, Calendar, Contacts, Notes, Mail, Messages, Photos) and notifications.
  Action signatures: name(req,opt?,a|b=one required; xor:a/b=exclusive). Unexpected fields fail.
  IDs are opaque prefixed strings—pass tool-returned IDs verbatim; omit optional filters when unneeded.
  Dates use ISO 8601: "YYYY-MM-DD" is all-day; "YYYY-MM-DDTHH:MM" uses local time zone; explicit offsets are preserved.
  Common params: cursor=next_cursor for pagination; request_id=24h idempotency key; if_version=expected version (CONFLICT if changed); boolean flags default false unless noted.
  mac-mcp prompts the user directly when confirmation is required—do not ask again in chat. If declined (PERMISSION_DENIED), do not retry.
  On permission errors, call access_read(action: "status") first, then access_request if needed.
  """

func log(_ s: String) {
  let line = "[\(DateCodec.format(Date()))] \(s)\n"
  FileHandle.standardError.write(Data(line.utf8))
}

func errPrint(_ s: String) {
  FileHandle.standardError.write(Data((s + "\n").utf8))
}

func makeRegistry() -> ToolRegistry {
  let r = ToolRegistry(tools: AllTools.make())
  Runtime.registry = r
  return r
}

func makeConfigProvider(
  _ registry: ToolRegistry, filePolicy: ConfigProvider.FilePolicy = .optional
) -> ConfigProvider {
  let provider = ConfigProvider(filePolicy: filePolicy, validate: { try registry.validate(config: $0) }, log: { log($0) })
  Runtime.configError = { provider.lastError }
  return provider
}

func loadValidatedConfig(_ registry: ToolRegistry, from path: String = Config.path) -> Config {
  do {
    let config = try Config.load(from: path)
    try registry.validate(config: config)
    return config
  } catch {
    let msg = (error as? ToolError)?.message ?? error.localizedDescription
    errPrint("Invalid config (\(path)): \(msg)")
    exit(1)
  }
}

/// Runs body inside an active NSApplication (alerts, location, and AppleScript require the main-thread run loop).
func runApp(_ body: @escaping @Sendable () async -> Int32) -> Never {
  let app = NSApplication.shared
  app.setActivationPolicy(.accessory)
  UI.appRunning = true
  Startup.run()
  Task {
    let code = await body()
    exit(code)
  }
  app.run()
  exit(0)
}

func serve(inputFD: Int32, output: FileHandle, registry: ToolRegistry, provider: ConfigProvider) async {
  let session = MCPSession(
    inputFD: inputFD, output: output, registry: registry, configProvider: provider,
    permissions: PermissionChecker(), localConfirmer: LocalConfirmer(), serverVersion: Runtime.version,
    instructions: instructions, log: { log($0) })
  await session.run()
}

enum AgentControl {
  static var service: SMAppService { SMAppService.agent(plistName: Runtime.agentLabel + ".plist") }

  static func statusText(_ s: SMAppService.Status) -> String {
    switch s {
    case .notRegistered: return "not_registered"
    case .enabled: return "enabled"
    case .requiresApproval: return "requires_approval (allow in System Settings > General > Login Items)"
    case .notFound: return "not_found (must run from inside .app)"
    @unknown default: return "unknown"
    }
  }

  static func launchctl(_ args: [String], capture: Bool = false) -> (Int32, String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    p.arguments = args
    let pipe = capture ? Pipe() : nil
    p.standardOutput = pipe ?? FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do {
      try p.run()
      let data = pipe?.fileHandleForReading.readDataToEndOfFile() ?? Data()
      p.waitUntilExit()
      return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    } catch {
      return (-1, "")
    }
  }

  static var domainTarget: String { "gui/\(getuid())/\(Runtime.agentLabel)" }

  static func isLoaded() -> Bool { launchctl(["print", domainTarget]).0 == 0 }

  static func isRunning() -> Bool {
    let (code, out) = launchctl(["print", domainTarget], capture: true)
    return code == 0 && out.contains("state = running")
  }

  static func bootout() { _ = launchctl(["bootout", domainTarget]) }

  static func kickstart(kill: Bool = false) {
    _ = launchctl(kill ? ["kickstart", "-k", domainTarget] : ["kickstart", domainTarget])
  }

  static func unregisterAndWait() {
    if service.status == .enabled || isLoaded() {
      try? service.unregister()
      bootout()
      for _ in 0..<50 where isLoaded() { usleep(100_000) }
    }
  }

  static func waitForRunning(attempts: Int = 50) -> Bool {
    for _ in 0..<attempts {
      if isRunning() { return true }
      usleep(100_000)
    }
    return false
  }
}

var argv = Array(CommandLine.arguments.dropFirst())
let allFlag = argv.contains("--all")
argv.removeAll { $0 == "--all" }
let command = argv.first ?? "stdio"

switch command {
case "stdio":
  if let fd = AgentSocket.connect() { StdioBridge.run(socketFD: fd) }
  if Bundle.main.bundleIdentifier != nil, AgentControl.service.status == .enabled {
    AgentControl.kickstart()
    for _ in 0..<30 {
      if let fd = AgentSocket.connect() { StdioBridge.run(socketFD: fd) }
      usleep(100_000)
    }
  }
  log("Background agent unavailable; falling back to in-process mode")
  Runtime.mode = "in_process"
  let registry = makeRegistry()
  let provider = makeConfigProvider(registry)
  runApp {
    await serve(inputFD: STDIN_FILENO, output: .standardOutput, registry: registry, provider: provider)
    return 0
  }

case "serve":
  Runtime.mode = "in_process"
  let registry = makeRegistry()
  let provider = makeConfigProvider(registry)
  runApp {
    await serve(inputFD: STDIN_FILENO, output: .standardOutput, registry: registry, provider: provider)
    return 0
  }

case "serve-http":
  let registry = makeRegistry()
  let explicitConfig = ProcessInfo.processInfo.environment["MAC_MCP_CONFIG"] != nil
  let service = MCPService(
    registry: registry,
    configProvider: makeConfigProvider(registry, filePolicy: explicitConfig ? .required : .optionalUntilCreated),
    permissions: PermissionChecker(),
    serverVersion: Runtime.version, instructions: instructions, log: { log($0) })
  do {
    let endpoint = try StreamableHTTP(
      arguments: Array(argv.dropFirst()), token: ProcessInfo.processInfo.environment["MAC_MCP_HTTP_TOKEN"],
      service: service, confirmer: LocalConfirmer())
    unsetenv("MAC_MCP_HTTP_TOKEN")
    runApp {
      do {
        try await endpoint.run()
        return 0
      } catch {
        errPrint("HTTP listener failed: \(error)")
        return 1
      }
    }
  } catch {
    errPrint("\(error)")
    exit(2)
  }

case "agent":
  Runtime.mode = "agent"
  let logDir = NSHomeDirectory() + "/Library/Logs/mac-mcp"
  try? FileManager.default.createDirectory(atPath: logDir, withIntermediateDirectories: true)
  freopen(logDir + "/agent.log", "a", stderr)
  let registry = makeRegistry()
  let provider = makeConfigProvider(registry)
  log("agent \(Runtime.version) started, pid \(getpid())")
  let server = UnixSocketServer { fd in
    Task {
      log("new connection fd=\(fd)")
      await serve(
        inputFD: fd, output: FileHandle(fileDescriptor: fd, closeOnDealloc: true), registry: registry,
        provider: provider)
      log("connection closed fd=\(fd)")
    }
  }
  do { try server.start() } catch {
    log("failed to start socket: \(error)")
    exit(1)
  }
  runApp {
    while true { try? await Task.sleep(for: .seconds(3600)) }
  }

case "install":
  do {
    AgentControl.unregisterAndWait()
    try AgentControl.service.register()
    AgentControl.kickstart(kill: true)
    if AgentControl.service.status == .enabled, !AgentControl.waitForRunning() {
      AgentControl.unregisterAndWait()
      try AgentControl.service.register()
      AgentControl.kickstart(kill: true)
      _ = AgentControl.waitForRunning()
    }
    print("Registered: \(AgentControl.statusText(AgentControl.service.status))")
  } catch {
    print("Registration failed: \(error)\nCurrent status: \(AgentControl.statusText(AgentControl.service.status))")
    exit(1)
  }

case "uninstall":
  do {
    let wasLoaded = AgentControl.isLoaded()
    if AgentControl.service.status != .notRegistered {
      try AgentControl.service.unregister()
    }
    if wasLoaded || AgentControl.isLoaded() {
      AgentControl.bootout()
      for _ in 0..<50 where AgentControl.isLoaded() { usleep(100_000) }
    }
    print("Unregistered")
  } catch {
    AgentControl.bootout()
    print("Unregistration failed: \(error)")
    exit(1)
  }

case "status":
  let registry = makeRegistry()
  print("Agent: \(Bundle.main.bundleIdentifier == nil ? "must run from inside .app to query" : AgentControl.statusText(AgentControl.service.status))")
  print("Socket: \(AgentSocket.connect().map { close($0); return "connected" } ?? "unreachable") (\(AgentSocket.path))")
  let cfgState: String
  if !FileManager.default.fileExists(atPath: Config.path) {
    cfgState = "default (not created)"
  } else {
    do {
      let c = try Config.load()
      try registry.validate(config: c)
      cfgState = "ok"
    } catch {
      let msg = (error as? ToolError)?.message ?? error.localizedDescription
      cfgState = "ERROR: \(msg)"
    }
  }
  print("Config: \(Config.path) (\(cfgState))")

case "tools":
  let registry = makeRegistry()
  let config: Config
  if allFlag {
    var c = Config()
    c.tools = ["all"]
    c.experimental = true
    config = c
  } else {
    config = loadValidatedConfig(registry)
  }
  print(registry.listJSON(config: config).encoded(pretty: true))

case "spec":
  let registry = makeRegistry()
  var config: Config
  if let i = argv.firstIndex(of: "--config") {
    guard i + 1 < argv.count else {
      print(usage)
      exit(2)
    }
    let path = (argv[i + 1] as NSString).expandingTildeInPath
    config = loadValidatedConfig(registry, from: path)
  } else {
    config = Config()
    config.tools = ["all"]
    config.experimental = true
  }
  print(registry.specJSON(config: config, serverVersion: Runtime.version, instructions: instructions).encoded(pretty: true))

case "call":
  guard argv.count >= 2 else {
    print(usage)
    exit(2)
  }
  let name = argv[1]
  let raw = argv.count >= 3 ? argv[2] : "{}"
  guard let parsed = try? JSON.parse(raw), let arguments = parsed.objectValue else {
    print("Arguments must be a JSON object: \(raw)")
    exit(2)
  }
  let registry = makeRegistry()
  var loaded = loadValidatedConfig(registry)
  if allFlag {
    loaded.tools = ["all"]
    loaded.experimental = true
  }
  let config = loaded
  runApp {
    let result = await registry.call(name: name, arguments: arguments, config: config) { tool, action in
      ToolContext(
        config: config, toolName: tool.name, actionName: action.name, confirmer: LocalConfirmer(),
        permissions: PermissionChecker(), progress: { v, t, m in log("progress \(v)/\(t ?? 0) \(m ?? "")") })
    }
    guard let result else {
      print("Unknown tool: \(name)")
      return 2
    }
    if let s = result.summary { print(s) }
    print(result.structured.encoded(pretty: true))
    if !result.images.isEmpty { print("(\(result.images.count) \(result.images.count == 1 ? "image" : "images"))") }
    return result.isError ? 1 : 0
  }

case "request":
  guard argv.count >= 2 else {
    print(usage)
    exit(2)
  }
  let domain = argv[1]
  let target = argv.count >= 3 ? argv[2] : nil
  runApp {
    let p: Permission? = domain == "automation" ? target.map { .automation($0) } : Permission.parse(domain)
    guard let p else {
      print("Unknown permission: \(domain)")
      return 2
    }
    let r = await PermissionChecker().request(p)
    print("\(p): \(r.outcome), current status \(r.status)")
    return 0
  }

case "-v", "--version", "version":
  print(Runtime.version)

case "-h", "--help", "help":
  print(usage)

default:
  print(usage)
  exit(2)
}
