import Foundation

/// What to say when a command-line tool that Umbra runs is not installed: which one, and how to get it.
/// One place, because the same tool is looked up by Run, Debug, Test, Coverage and Profile.
enum IDEMissingTool {
    static let swift = "Could not find Swift. Install Xcode or a Swift toolchain, or choose one in Settings ▸ Swift."
    static let xcodebuild = """
        Could not find xcodebuild. Install Xcode, open it once, then choose it in Xcode ▸ Settings ▸ Locations ▸ Command \
        Line Tools.
        """
    static let lldb = "Could not find the Swift debugger (lldb-dap). It comes with Xcode 16 and later. "
        + "Install Xcode, then choose it in Xcode ▸ Settings ▸ Locations ▸ Command Line Tools."
    static let xctest = "Could not find xctest, which runs the tests. It comes with Xcode. "
        + "Install Xcode, then choose it in Xcode ▸ Settings ▸ Locations ▸ Command Line Tools."
    static let xctrace = "Could not find the profiling tools (xctrace). They come with Xcode. "
        + "Install Xcode, then choose it in Xcode ▸ Settings ▸ Locations ▸ Command Line Tools."
    static let swiftFormat = "Could not find swift-format. Install Xcode 16 or later, or set its path in Settings ▸ Swift."
    static let gradle = "Could not find Gradle. Add the Gradle wrapper (gradlew) to the project, or install Gradle and reload the project."
    static let maven = "Could not find Maven. Add the Maven wrapper (mvnw) to the project, install Maven, or set its executable in Settings ▸ Java."
    static let jdk = "No JDK found. Install one, then choose it in File ▸ Project JDK."
    static let node = "Could not find Node.js, which runs JavaScript files. Install it, then reopen Umbra."

    /// `npm`, `yarn`, `pnpm` or `bun`, the one the project's lock file asks for.
    static func packageManager(_ name: String) -> String {
        name == "npm"
            ? "No npm found on PATH. Install Node.js, which includes it, then reload the project."
            : "No \(name) found on PATH. This project uses \(name). Install it, then reload the project."
    }

    /// There is no setting for this path, so the message has to carry the whole step.
    static var javaScriptDebugger: String {
        let domain = Bundle.main.bundleIdentifier ?? "Umbra"
        return "Debugging JavaScript needs Microsoft's js-debug, which is not part of Umbra. "
            + "Download js-debug-dap from github.com/microsoft/vscode-js-debug/releases and unpack it. "
            + "Then run this in Terminal with the path to its dapDebugServer.js: "
            + "defaults write \(domain) umbra.jsDebugPath /path/to/dapDebugServer.js"
    }
}
