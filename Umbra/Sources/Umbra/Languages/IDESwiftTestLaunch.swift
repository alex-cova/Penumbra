import Foundation
import SubprocessKit
import SwiftIntelligence

/// What `lldb-dap` has to start to stop inside a Swift test.
///
/// XCTest and Swift Testing have different entry points: `xctest -XCTest Class/method bundle` only
/// runs XCTest, so a `@Test` needs `swiftpm-testing-helper`, the program `swift test` itself starts.
enum IDESwiftTestLaunch {
    enum Framework: Equatable {
        case xctest
        case swiftTesting
    }

    // MARK: Which framework

    /// The framework of the test or suite declared on `line` (1-based), or of the whole file when
    /// `line` is nil. A file holding both counts as XCTest.
    static func framework(of text: String, line: Int?) -> Framework {
        guard let parsed = SwiftAnalysis.parse(text) else { return .xctest }
        func isSwiftTesting(_ declaration: SwiftFileModel.Declaration) -> Bool {
            declaration.attributes.contains("Test") || declaration.attributes.contains("Suite")
                || declaration.members.contains(where: isSwiftTesting)
        }
        func find(_ declarations: [SwiftFileModel.Declaration], line: Int) -> SwiftFileModel.Declaration? {
            for declaration in declarations {
                if parsed.text.position(atByte: declaration.nameBytes.lowerBound).line + 1 == line { return declaration }
                if let found = find(declaration.members, line: line) { return found }
            }
            return nil
        }
        if let line {
            guard let declaration = find(parsed.model.declarations, line: line) else { return .xctest }
            return isSwiftTesting(declaration) ? .swiftTesting : .xctest
        }
        if parsed.model.declarations.contains(where: { $0.inherits.contains("XCTestCase") }) { return .xctest }
        return parsed.model.declarations.contains(where: isSwiftTesting) ? .swiftTesting : .xctest
    }

    // MARK: Swift Testing arguments

    /// The `--filter` regular expression for `Module.`, `Module.Suite`, `Module.Suite/test` or
    /// `Module.test`. Swift Testing matches it against `Module.Outer/Suite/test()/File.swift:1:2`.
    static func swiftTestingFilter(from filter: String) -> String? {
        let pieces = filter.split(separator: "/", maxSplits: 1).map(String.init)
        guard let head = pieces.first, !head.isEmpty else { return nil }
        let dot = head.firstIndex(of: ".")
        let module = dot.map { String(head[..<$0]) }
        let name = dot.map { String(head[head.index(after: $0)...]) } ?? head
        let prefix = module.map { "^" + NSRegularExpression.escapedPattern(for: $0) + "\\." } ?? ""
        if name.isEmpty { return prefix.isEmpty ? nil : prefix }
        // `(.*/)?` lets a suite nested in another one match by its own name.
        let type = prefix + "(.*/)?" + NSRegularExpression.escapedPattern(for: name)
        if pieces.count == 2 { return type + "/" + NSRegularExpression.escapedPattern(for: pieces[1]) + "\\(" }
        return type + "(\\(|/|$)"
    }

    /// The Mach-O inside an `.xctest` bundle.
    static func bundleExecutable(of bundle: URL) -> URL {
        bundle.appendingPathComponent("Contents/MacOS")
            .appendingPathComponent(bundle.deletingPathExtension().lastPathComponent)
    }

    static func swiftTestingArguments(filter: String, bundle: URL) -> [String] {
        var arguments = [
            "--test-bundle-path", bundleExecutable(of: bundle).path,
            "--testing-library", "swift-testing"
        ]
        if let pattern = swiftTestingFilter(from: filter) { arguments += ["--filter", pattern] }
        return arguments
    }

    /// Where the test bundle's `@rpath` frameworks are: what `swift test` puts on the dyld paths.
    static func environment(platformPath: String, productsDirectory: URL) -> [String: String] {
        let developer = platformPath + "/Developer"
        return [
            "DYLD_FRAMEWORK_PATH":
                "\(productsDirectory.path):\(developer)/Library/Frameworks:\(developer)/Library/PrivateFrameworks",
            "DYLD_LIBRARY_PATH": "\(productsDirectory.path):\(developer)/usr/lib"
        ]
    }

    /// `swiftpm-testing-helper` beside the toolchain of `swift`. `xcrun --find` does not list it.
    static func testingHelper(forSwift swift: String) -> String? {
        let helper = URL(fileURLWithPath: swift).resolvingSymlinksInPath()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("libexec/swift/pm/swiftpm-testing-helper").path
        return FileManager.default.isExecutableFile(atPath: helper) ? helper : nil
    }

    // MARK: Resolving

    /// The helper for the `swift` that built the tests. `/usr/bin/swift` is a shim, so it is asked
    /// of `xcrun` instead.
    static func resolveTestingHelper(swift: String?) async -> String? {
        if let swift, swift != "/usr/bin/swift", let helper = testingHelper(forSwift: swift) { return helper }
        guard let toolchainSwift = await xcrun(["--find", "swift"]) else { return nil }
        return testingHelper(forSwift: toolchainSwift)
    }

    static func resolvePlatformPath() async -> String? {
        await xcrun(["--sdk", "macosx", "--show-sdk-platform-path"])
    }

    private static func xcrun(_ arguments: [String]) async -> String? {
        var request = SubprocessRequest(executable: "/usr/bin/xcrun", arguments: arguments)
        request.timeout = .seconds(20)
        guard let result = try? await SubprocessRunner.run(request), result.exit.succeeded else { return nil }
        let output = result.stdout.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return output.isEmpty ? nil : output
    }
}

extension DAPDebugSession {
    /// Starts a built test bundle under `lldb-dap`: `xctest -XCTest Class/method bundle` for
    /// XCTest, `swiftpm-testing-helper` for Swift Testing.
    func launchTests(
        framework: IDESwiftTestLaunch.Framework, filter: String, bundle: URL, productsDirectory: URL,
        workingDirectory: URL, lineBreakpoints: [String: [DAPLineBreakpoint]], userPath: String?, swift: String?
    ) async {
        guard let adapter = await LLDBDAPAdapter.discover(userPath: userPath) else {
            noteFailure(IDEMissingTool.lldb)
            return
        }
        if framework == .swiftTesting {
            if let helper = await IDESwiftTestLaunch.resolveTestingHelper(swift: swift),
               let platform = await IDESwiftTestLaunch.resolvePlatformPath() {
                await launch(
                    adapterPath: adapter, program: URL(fileURLWithPath: helper),
                    workingDirectory: workingDirectory, lineBreakpoints: lineBreakpoints,
                    arguments: IDESwiftTestLaunch.swiftTestingArguments(filter: filter, bundle: bundle),
                    environment: IDESwiftTestLaunch.environment(
                        platformPath: platform, productsDirectory: productsDirectory))
                return
            }
            console.appendNote("Breakpoints in Swift Testing tests will not stop: swiftpm-testing-helper is missing. Update Xcode to get it.")
        }
        guard let xctest = await IDESwiftRunProvider.resolveXCTest() else {
            noteFailure(IDEMissingTool.xctest)
            return
        }
        await launch(
            adapterPath: adapter, program: URL(fileURLWithPath: xctest), workingDirectory: workingDirectory,
            lineBreakpoints: lineBreakpoints,
            arguments: IDESwiftRunProvider.xctestArguments(filter: filter, bundle: bundle))
    }
}
