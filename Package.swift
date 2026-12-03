// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "mac-mcp",
  platforms: [.macOS(.v14)],
  products: [
    .executable(name: "mac-mcp", targets: ["mac-mcp"]),
  ],
  targets: [
    .target(name: "MacMCPCore"),
    .target(name: "MacMCPDomains", dependencies: ["MacMCPCore"]),
    .executableTarget(name: "mac-mcp", dependencies: ["MacMCPCore", "MacMCPDomains"]),
    .testTarget(name: "MacMCPCoreTests", dependencies: ["MacMCPCore"]),
    .testTarget(name: "MacMCPDomainsTests", dependencies: ["MacMCPCore", "MacMCPDomains"]),
  ],
  swiftLanguageModes: [.v5]
)
