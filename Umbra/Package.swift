// swift-tools-version: 6.2
// Umbra, the macOS editor app. The engine and the IDE-intelligence libraries live in the root
// package (`..`); this package owns the app, its ACP agent and everything the libraries must not
// link: the agent harness (AgentKit, MLX, Apple Intelligence), the terminal, Sparkle, the
// diagram renderer and the database client.
//
// Swift 6 language mode is enabled on every target. Do not set `defaultIsolation: MainActor`
// (SE-0476): the engine's actors and background parses must stay nonisolated by default.

import Foundation
import PackageDescription

let swift6: [SwiftSetting] = [.swiftLanguageMode(.v6)]

/// The JaCoCo agent and CLI that `Sources/Umbra/Tools/JaCoCo/fetch.sh` downloads. They are not
/// committed, and a missing resource fails the whole build, so a checkout that has not run the
/// script just builds an Umbra that says "not bundled" for Run with Coverage.
let umbraJaCoCoResources: [Resource] = {
    let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("Sources/Umbra/Tools/JaCoCo/build")
    return ["jacocoagent.jar", "jacococli.jar"].compactMap { name in
        FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path)
            ? .copy("Tools/JaCoCo/build/\(name)") : nil
    }
}()

let package = Package(
    name: "Umbra",
    platforms: [
        .macOS(.v26)
    ],
    products: [
        .library(name: "UmbraAgentSupport", targets: ["UmbraAgentSupport"]),
        .library(name: "UmbraMCPSupport", targets: ["UmbraMCPSupport"]),
        .executable(name: "umbra-agent", targets: ["UmbraAgent"]),
        .executable(name: "umbra-conversation-mcp", targets: ["UmbraConversationMCP"]),
        .executable(name: "umbra-mcp", targets: ["UmbraMCP"])
    ],
    dependencies: [
        .package(name: "Penumbra", path: ".."),
        .package(path: "../Packages/AgentKit"),
        .package(path: "../Packages/AgentKitMLX"),
        .package(path: "../Packages/AgentKitApple"),
        .package(path: "../Packages/DatabaseKit"),
        .package(url: "https://github.com/alex-cova/DiagramKit", from: "1.1.0"),
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.6.0"),
        .package(url: "https://github.com/apple/xcode-project-format", from: "0.1.0"),
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", from: "1.0.0"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.65.0")
    ],
    targets: [
        // Prebuilt libghostty-vt 1.0.1 (tag vt-1.0.1, commit
        // 108cacb17ed8990840cd14abfce43d8ed8503ca1). Official XCFramework from
        // release.files.ghostty.org, macOS arm64+x86_64 plus the iOS slices
        // Umbra does not link. See THIRD_PARTY_NOTICES.md.
        .binaryTarget(name: "GhosttyVt", path: "Vendor/GhosttyVt.xcframework"),
        // Headless agent pieces shared by the app, the CLI and the ACP agent
        // (docs/harness/agent-harness-6.md Phase 1): the provider factory, permission
        // files, command runner/environment, output scrubber, sandbox, key store, and
        // the host-independent `run_command` plus the headless run driver.
        .target(
            name: "UmbraAgentSupport",
            dependencies: [
                .product(name: "AgentKit", package: "AgentKit"),
                .product(name: "AgentKitMLX", package: "AgentKitMLX"),
                .product(name: "LocalModelStore", package: "AgentKitMLX"),
                .product(name: "AgentKitApple", package: "AgentKitApple"),
                .product(name: "SubprocessKit", package: "Penumbra")
            ],
            swiftSettings: swift6
        ),
        // Umbra as an ACP agent on stdio (docs/ACP_PLAN.md Phase 2): any ACP client can drive
        // an AgentSession built from the user's configured provider.
        .executableTarget(
            name: "UmbraACP",
            dependencies: [
                "UmbraAgentSupport",
                .product(name: "AgentKit", package: "AgentKit"),
                .product(name: "AgentKitMLX", package: "AgentKitMLX"),
                .product(name: "LocalModelStore", package: "AgentKitMLX")
            ],
            swiftSettings: swift6
        ),
        // Headless agent CLI (docs/harness/agent-harness-6.md Phase 2): `umbra-agent run`
        // for scripts, git hooks and CI. Links the app's UI never: Foundation only.
        .executableTarget(
            name: "UmbraAgent",
            dependencies: [
                "UmbraAgentSupport"
            ],
            swiftSettings: swift6
        ),
        // The MCP server an external ACP agent gets for `read_conversation` after a handoff
        // (docs/harness/agent-harness-10.md). Ships beside the app binary in Contents/MacOS.
        .executableTarget(
            name: "UmbraConversationMCP",
            dependencies: [
                .product(name: "AgentKit", package: "AgentKit")
            ],
            swiftSettings: swift6
        ),
        // Shared discovery descriptor and constants for Umbra's IDE MCP Server and `umbra-mcp` CLI.
        .target(
            name: "UmbraMCPSupport",
            dependencies: [
                .product(name: "MCP", package: "swift-sdk")
            ],
            swiftSettings: swift6
        ),
        // Thin stdio-to-Streamable-HTTP bridge CLI for external MCP clients (Claude Desktop, etc.).
        // Ships beside the app binary in Contents/MacOS.
        .executableTarget(
            name: "UmbraMCP",
            dependencies: [
                "UmbraMCPSupport",
                .product(name: "MCP", package: "swift-sdk")
            ],
            swiftSettings: swift6
        ),
        .executableTarget(
            name: "Umbra",
            dependencies: [
                "UmbraAgentSupport",
                "UmbraMCPSupport",
                .product(name: "Penumbra", package: "Penumbra"),
                .product(name: "PenumbraLanguages", package: "Penumbra"),
                .product(name: "PenumbraMarkdownLanguage", package: "Penumbra"),
                .product(name: "EditorIntelligence", package: "Penumbra"),
                .product(name: "EditorIntelligenceLSP", package: "Penumbra"),
                .product(name: "JavaIntelligence", package: "Penumbra"),
                .product(name: "SpringIntelligence", package: "Penumbra"),
                .product(name: "SwiftIntelligence", package: "Penumbra"),
                .product(name: "TypeScriptIntelligence", package: "Penumbra"),
                .product(name: "GitIntelligence", package: "Penumbra"),
                .product(name: "SubprocessKit", package: "Penumbra"),
                .product(name: "HexKit", package: "Penumbra"),
                .product(name: "AgentKit", package: "AgentKit"),
                .product(name: "AgentKitMLX", package: "AgentKitMLX"),
                .product(name: "LocalModelStore", package: "AgentKitMLX"),
                .product(name: "AgentKitApple", package: "AgentKitApple"),
                "GhosttyVt",
                .product(name: "DiagramKit", package: "DiagramKit"),
                .product(name: "Sparkle", package: "Sparkle"),
                .product(name: "XcodeProjectFormat", package: "xcode-project-format"),
                .product(name: "DatabaseKit", package: "DatabaseKit"),
                .product(name: "MCP", package: "swift-sdk"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio")
            ],
            path: "Sources/Umbra",
            exclude: [
                "Agent/CLAUDE.md",
                "Agent/ACP/CLAUDE.md",
                "Agent/AIMode/CLAUDE.md",
                "Agent/Commands/CLAUDE.md",
                "Agent/Composer/CLAUDE.md",
                "Agent/MCP/CLAUDE.md",
                "Agent/Mentions/CLAUDE.md",
                "Agent/Panel/CLAUDE.md",
                "Agent/Permissions/CLAUDE.md",
                "Bookmarks/CLAUDE.md",
                "Coverage/CLAUDE.md",
                "Database/CLAUDE.md",
                "DependencyAudit/CLAUDE.md",
                "Debug/CLAUDE.md",
                "Diagrams/CLAUDE.md",
                "Diff/CLAUDE.md",
                "Git/CLAUDE.md",
                "GitWorkspace/CLAUDE.md",
                "HTTP/CLAUDE.md",
                "Inspections/CLAUDE.md",
                "Languages/CLAUDE.md",
                "LocalHistory/CLAUDE.md",
                "MultiBuffer/CLAUDE.md",
                "Profiler/CLAUDE.md",
                "HeapDump/CLAUDE.md",
                "Projects/CLAUDE.md",
                "ProjectWizard/CLAUDE.md",
                "Run/CLAUDE.md",
                "Saving/CLAUDE.md",
                "StructuralSearch/CLAUDE.md",
                "Swift/CLAUDE.md",
                "SwiftUIPreview/CLAUDE.md",
                "Telemetry/CLAUDE.md",
                "Terminal/CLAUDE.md",
                "TextTools/CLAUDE.md",
                "SplitView/LICENSE",
                "SplitView/README.md",
                "Tools/JavaDebugAdapter/build.sh",
                "Tools/JavaDebugAdapter/build/classes",
                "Tools/JavaDebugAdapter/build/test-classes",
                "Tools/JavaDebugAdapter/build/test-sources.txt",
                "Tools/JavaDebugAdapter/build/sources.txt",
                "Tools/JavaDebugAdapter/src",
                "Tools/JavaAnalysisServer/build.sh",
                "Tools/JavaAnalysisServer/build/classes",
                "Tools/JavaAnalysisServer/build/sources.txt",
                "Tools/JavaAnalysisServer/src",
                "Tools/JaCoCo/fetch.sh"
            ],
            resources: [
                .copy("Tools/JavaDebugAdapter/build/java-debug-adapter.jar"),
                .copy("Tools/JavaAnalysisServer/build/java-analysis-server.jar"),
                .copy("Agent/Skills"),
                .copy("../../umbra.png")
            ] + umbraJaCoCoResources,
            swiftSettings: swift6
        ),
        .testTarget(
            name: "UmbraTests",
            dependencies: [
                "Umbra",
                // Built for the tests that start it the way an external agent does.
                "UmbraConversationMCP",
                "UmbraMCP",
                "UmbraMCPSupport",
                "UmbraAgentSupport",
                .product(name: "MCP", package: "swift-sdk"),
                .product(name: "Penumbra", package: "Penumbra"),
                .product(name: "PenumbraLanguages", package: "Penumbra"),
                .product(name: "EditorIntelligence", package: "Penumbra"),
                .product(name: "EditorIntelligenceLSP", package: "Penumbra"),
                .product(name: "JavaIntelligence", package: "Penumbra"),
                .product(name: "LanguageSyntax", package: "Penumbra"),
                .product(name: "SwiftIntelligence", package: "Penumbra"),
                .product(name: "TypeScriptIntelligence", package: "Penumbra"),
                .product(name: "GitIntelligence", package: "Penumbra"),
                .product(name: "SubprocessKit", package: "Penumbra"),
                .product(name: "HexKit", package: "Penumbra"),
                .product(name: "AgentKit", package: "AgentKit"),
                .product(name: "AgentKitMLX", package: "AgentKitMLX"),
                .product(name: "LocalModelStore", package: "AgentKitMLX"),
                .product(name: "AgentKitApple", package: "AgentKitApple"),
                .product(name: "DiagramKit", package: "DiagramKit"),
                .product(name: "XcodeProjectFormat", package: "xcode-project-format"),
                .product(name: "DatabaseKit", package: "DatabaseKit")
            ],
            exclude: ["markdown-preview-test.md"],
            resources: [.copy("Fixtures")],
            swiftSettings: swift6
        )
    ]
)
