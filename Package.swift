// swift-tools-version: 6.2
import PackageDescription

let package = Package(
  name: "Walrus",
  platforms: [.macOS(.v14)],
  products: [
    .executable(name: "Walrus", targets: ["Walrus"]),
    .executable(name: "walrus-mcp", targets: ["WalrusMCP"]),
    .executable(name: "acp-smoke", targets: ["ACPSmoke"]),
    .executable(name: "walrus-tests", targets: ["WalrusTests"]),
  ],
  dependencies: [
    .package(url: "https://github.com/jpsim/Yams.git", from: "6.4.1"),
    .package(url: "https://github.com/Lakr233/libghostty-spm", from: "2.2.2026113001"),
    .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.6.0"),
  ],
  targets: [
    // UI-free logic: ACP client, store, config, git, tmux, usage. Unit-tested.
    .target(name: "WalrusCore", dependencies: ["Yams"], swiftSettings: [.swiftLanguageMode(.v5)]),
    // The built-in browser's WebKit engine (`browser_*` tools), shared by the app and acp-smoke.
    .target(name: "WalrusBrowser", dependencies: ["WalrusCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
    // The SwiftUI app.
    .executableTarget(
      name: "Walrus",
      dependencies: [
        "WalrusCore",
        "WalrusBrowser",
        .product(name: "GhosttyTerminal", package: "libghostty-spm"),
        .product(name: "Sparkle", package: "Sparkle"),
      ],
      swiftSettings: [.swiftLanguageMode(.v5)],
      // Sparkle.framework is embedded in Walrus.app/Contents/Frameworks (scripts/bundle.sh).
      linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
    ),
    // Lightweight stdio MCP bridge injected into ACP sessions for cross-agent subagents.
    .executableTarget(
      name: "WalrusMCP", dependencies: ["WalrusCore"],
      swiftSettings: [.swiftLanguageMode(.v5)]),
    // CLI that drives each ACP agent headlessly, for testing and fixture capture.
    .executableTarget(
      name: "ACPSmoke", dependencies: ["WalrusCore", "WalrusBrowser"],
      swiftSettings: [.swiftLanguageMode(.v5)]),
    // Plain executable test runner: XCTest/Testing need full Xcode, and we only
    // require the Command Line Tools. Run with `swift run walrus-tests`.
    .executableTarget(
      name: "WalrusTests", dependencies: ["WalrusCore", "WalrusMCP"], path: "Tests/WalrusTests",
      swiftSettings: [.swiftLanguageMode(.v5)]),
  ]
)
