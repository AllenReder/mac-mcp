import Foundation

/// Unix domain socket used by the background agent.
public enum AgentSocket {
  public static var path: String {
    if let p = ProcessInfo.processInfo.environment["MAC_MCP_SOCKET"], !p.isEmpty { return p }
    return NSHomeDirectory() + "/Library/Application Support/mac-mcp/agent.sock"
  }

  static func address(_ path: String) -> sockaddr_un? {
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
    withUnsafeMutableBytes(of: &addr.sun_path) { raw in
      for (i, b) in bytes.enumerated() { raw[i] = b }
      raw[bytes.count] = 0
    }
    return addr
  }

  /// Connects to the background agent, returning nil on failure.
  public static func connect(path: String = AgentSocket.path) -> Int32? {
    guard var addr = address(path) else { return nil }
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    let ok = withUnsafePointer(to: &addr) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    if ok != 0 {
      close(fd)
      return nil
    }
    return fd
  }
}

/// Unix socket server for the background agent: spawns one MCP session per connection and accepts only same-UID peers.
public final class UnixSocketServer: @unchecked Sendable {
  private let path: String
  private let onConnection: @Sendable (Int32) -> Void
  private var listenFD: Int32 = -1

  public init(path: String = AgentSocket.path, onConnection: @escaping @Sendable (Int32) -> Void) {
    self.path = path
    self.onConnection = onConnection
  }

  public func start() throws {
    let dir = (path as NSString).deletingLastPathComponent
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    unlink(path)
    guard var addr = AgentSocket.address(path) else { throw ToolError.app("Socket path too long: \(path)") }
    listenFD = socket(AF_UNIX, SOCK_STREAM, 0)
    guard listenFD >= 0 else { throw ToolError.app("socket() failed: \(errno)") }
    let bound = withUnsafePointer(to: &addr) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    guard bound == 0 else { throw ToolError.app("bind() failed: \(String(cString: strerror(errno)))") }
    chmod(path, 0o600)
    guard listen(listenFD, 16) == 0 else { throw ToolError.app("listen() failed: \(errno)") }
    let fd = listenFD
    let handler = onConnection
    let thread = Thread {
      while true {
        let client = accept(fd, nil, nil)
        if client < 0 {
          if errno == EINTR { continue }
          break
        }
        var uid: uid_t = 0
        var gid: gid_t = 0
        if getpeereid(client, &uid, &gid) != 0 || uid != getuid() {
          close(client)
          continue
        }
        var on: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        handler(client)
      }
    }
    thread.name = "mac-mcp.accept"
    thread.start()
  }
}

/// Thin entrypoint bridging stdio to the background agent's socket; exits when either side closes.
public enum StdioBridge {
  public static func run(socketFD: Int32) -> Never {
    func pump(_ from: Int32, _ to: Int32) {
      var buf = [UInt8](repeating: 0, count: 65536)
      while true {
        let n = read(from, &buf, buf.count)
        if n <= 0 { break }
        var off = 0
        while off < n {
          let w = buf.withUnsafeBytes { write(to, $0.baseAddress! + off, n - off) }
          if w <= 0 { return }
          off += w
        }
      }
    }
    let up = Thread {
      pump(STDIN_FILENO, socketFD)
      shutdown(socketFD, SHUT_WR)
    }
    up.start()
    pump(socketFD, STDOUT_FILENO)
    exit(0)
  }
}
