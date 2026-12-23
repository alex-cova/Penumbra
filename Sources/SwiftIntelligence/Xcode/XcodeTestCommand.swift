import Foundation

/// The `xcodebuild test` commands behind Run Tests for an Xcode project, and the `xcresulttool`
/// reading of their result bundles. Pure: nothing here starts a process.
///
/// Mac tests need no particular `-destination`; iOS tests run on a simulator. Selection is `-only-testing:<target>[/<class>[/<method>]]`, and every run writes a
/// result bundle (`-resultBundlePath`) that `xcresulttool get test-results tests` turns into the
/// shared `JavaTestRunResult` shape the Test Results tab reads.
public enum XcodeTestCommand {
    /// `xcodebuild test -project <project> -scheme <scheme> -destination <destination>
    /// -derivedDataPath <cache> -resultBundlePath <cache>/<n>.xcresult [-enableCodeCoverage YES]
    /// [-only-testing <target>[/<class>[/<method>]]]…`, as the plan fixed it. Nothing is written
    /// into the project: the build and the bundle both live in the cache.
    public static func testArguments(
        project: URL? = nil, workspace: URL? = nil, scheme: String, destination: String? = nil,
        derivedDataPath: URL? = nil, resultBundlePath: URL? = nil,
        tests: [String] = [], coverage: Bool = false
    ) -> [String] {
        var arguments = ["test"]
        arguments += containerArguments(project: project, workspace: workspace)
        arguments += ["-scheme", scheme]
        if let destination { arguments += ["-destination", destination] }
        if let derivedDataPath { arguments += ["-derivedDataPath", derivedDataPath.path] }
        if let resultBundlePath { arguments += ["-resultBundlePath", resultBundlePath.path] }
        if coverage { arguments += ["-enableCodeCoverage", "YES"] }
        for test in tests { arguments += ["-only-testing", test] }
        return arguments
    }

    /// `-workspace` when there is one (it brings in its other projects), else `-project`.
    public static func containerArguments(project: URL?, workspace: URL?) -> [String] {
        if let workspace { return ["-workspace", workspace.path] }
        if let project { return ["-project", project.path] }
        return []
    }

    /// The schemes `xcodebuild -list -json` knows, in its order.
    public static func schemes(from output: Data) -> [String] {
        guard let json = try? JSONSerialization.jsonObject(with: output) as? [String: Any],
              let project = (json["workspace"] ?? json["project"]) as? [String: Any],
              let schemes = project["schemes"] as? [String] else { return [] }
        return schemes
    }

    /// `xcodebuild build -project <project> -scheme <scheme> -configuration <configuration>
    /// -derivedDataPath <cache> build`: a build into the cache, Release for Profile and Debug for
    /// Run and Debug. `action` is `build-for-testing` when the test bundle is wanted.
    public static func buildArguments(
        project: URL? = nil, workspace: URL? = nil, scheme: String, configuration: String = "Release",
        derivedDataPath: URL? = nil, destination: String? = nil, action: String = "build"
    ) -> [String] {
        var arguments = [action]
        arguments += containerArguments(project: project, workspace: workspace)
        arguments += ["-scheme", scheme, "-configuration", configuration]
        if let derivedDataPath { arguments += ["-derivedDataPath", derivedDataPath.path] }
        if let destination { arguments += ["-destination", destination] }
        arguments += [action]
        return arguments
    }

    /// `xcodebuild -project <project> -scheme <scheme> -configuration <configuration>
    /// -derivedDataPath <cache> -showBuildSettings -json`: where the last build left the product,
    /// for Profile. The configuration and cache must match the build, or the settings answer
    /// with the default location.
    public static func showBuildSettingsArguments(
        project: URL? = nil, workspace: URL? = nil, scheme: String, configuration: String = "Release",
        derivedDataPath: URL? = nil, destination: String? = nil, action: String? = nil
    ) -> [String] {
        var arguments: [String] = []
        arguments += containerArguments(project: project, workspace: workspace)
        arguments += ["-scheme", scheme, "-configuration", configuration]
        if let derivedDataPath { arguments += ["-derivedDataPath", derivedDataPath.path] }
        if let destination { arguments += ["-destination", destination] }
        arguments += ["-showBuildSettings", "-json"]
        if let action { arguments += [action] }
        return arguments
    }

    /// `xcodebuild -project <project> -target <target> … -showBuildSettings -json`: how the target is
    /// configured, whatever destinations there are.
    public static func targetSettingsArguments(project: URL, target: String, configuration: String = "Debug") -> [String] {
        ["-project", project.path, "-target", target, "-configuration", configuration, "-showBuildSettings", "-json"]
    }

    /// What one target's build left behind, from `-showBuildSettings -json`.
    public struct Product: Equatable, Sendable {
        /// `TARGET_BUILD_DIR`: where the product is, and where its sibling frameworks are.
        public var directory: URL
        /// The program inside the product: `Foo.app/Contents/MacOS/Foo`, or a tool itself.
        public var executable: URL?
        /// The product itself, such as `FooTests.xctest`.
        public var product: URL?
        public var moduleName: String?
        /// The app an app-hosted test bundle is injected into.
        public var testHost: String?
        public var bundleIdentifier: String? = nil
    }

    public enum Platform: Equatable, Sendable {
        case mac
        /// Built for iOS only, so it runs in the Simulator, on iOS `minimum` or later.
        case iOSSimulator(minimum: String?)
    }

    /// The platform of `target` from `-showBuildSettings -json`. One that also builds for macOS
    /// (multiplatform, Mac Catalyst) runs on the Mac.
    public static func platform(from output: Data, target: String? = nil) -> Platform {
        let entries = buildSettings(from: output)
        let entry = entries.first { $0.target == target } ?? entries.first
        guard let settings = entry?.buildSettings, let supported = settings["SUPPORTED_PLATFORMS"]?.split(separator: " "),
              supported.contains("iphonesimulator"), !supported.contains("macosx") else { return .mac }
        return .iOSSimulator(minimum: settings["IPHONEOS_DEPLOYMENT_TARGET"])
    }

    /// The product of `target`, or of the first entry that has one when `target` is nil.
    public static func product(from output: Data, target: String? = nil) -> Product? {
        for entry in buildSettings(from: output) where target == nil || entry.target == target {
            let settings = entry.buildSettings
            guard let directory = settings["TARGET_BUILD_DIR"], !directory.isEmpty else { continue }
            let root = URL(fileURLWithPath: directory)
            func inside(_ key: String) -> URL? {
                guard let path = settings[key], !path.isEmpty else { return nil }
                return root.appendingPathComponent(path)
            }
            let host = settings["TEST_HOST"]
            return Product(
                directory: root, executable: inside("EXECUTABLE_PATH"), product: inside("FULL_PRODUCT_NAME"),
                moduleName: settings["PRODUCT_MODULE_NAME"], testHost: host?.isEmpty == false ? host : nil,
                bundleIdentifier: settings["PRODUCT_BUNDLE_IDENTIFIER"])
        }
        return nil
    }

    /// The product executable from `-showBuildSettings -json`.
    public static func executableURL(from output: Data, target: String? = nil) -> URL? {
        product(from: output, target: target)?.executable
    }

    /// Every `[...]` run in the output is tried in order: a run's joined output keeps
    /// `xcodebuild`'s stderr warnings (with their own `[pid:tid]` brackets) around the JSON, so
    /// the first brackets are rarely the array.
    private static func buildSettings(from output: Data) -> [BuildSettings] {
        guard let text = String(data: output, encoding: .utf8) else { return [] }
        var search = text.startIndex
        while let open = text[search...].firstIndex(of: "["), let array = jsonArray(from: open, in: text) {
            if let json = array.data(using: .utf8),
               let settings = try? JSONDecoder().decode([BuildSettings].self, from: json), !settings.isEmpty {
                return settings
            }
            search = text.index(after: open)
        }
        return []
    }

    private struct BuildSettings: Decodable {
        var target: String?
        var buildSettings: [String: String]
    }

    /// The balanced `[...]` run starting at `open`, skipping quoted brackets, else nil.
    static func jsonArray(from open: String.Index, in text: String) -> String? {
        var depth = 0
        var inString = false
        var escaped = false
        var index = open
        while index < text.endIndex {
            let character = text[index]
            if inString {
                if escaped { escaped = false } else if character == "\\" { escaped = true }
                else if character == "\"" { inString = false }
            } else if character == "\"" { inString = true }
            else if character == "[" { depth += 1 }
            else if character == "]" {
                depth -= 1
                if depth == 0 { return String(text[open...index]) }
            }
            index = text.index(after: index)
        }
        return nil
    }

    /// The `-only-testing` selector for a target, class, or method.
    public static func onlyTesting(target: String, class testClass: String? = nil, method: String? = nil) -> String {
        var selector = target
        if let testClass { selector += "/\(testClass)" }
        if let method { selector += "/\(method)" }
        return selector
    }

    /// `xcrun xcresulttool get test-results tests --path <bundle>`.
    public static func testResultArguments(resultBundlePath: URL) -> [String] {
        ["xcresulttool", "get", "test-results", "tests", "--path", resultBundlePath.path]
    }

    // MARK: - Results

    /// One test method's outcome, in the shared Test Results shape.
    public struct TestSourceLocation: Decodable, Sendable, Equatable {
        public let filePath: String
        public let lineNumber: Int
    }

    public struct TestRun: Sendable, Equatable {
        public enum Status: Sendable, Equatable {
            case passed
            case failed
            case skipped
        }

        public var name: String
        public var className: String
        /// The test target that ran it (the xcresult `Target` node): the first `-only-testing`
        /// component when rerunning just this run.
        public var target: String
        public var status: Status
        public var duration: TimeInterval
        public var message: String?
        public var failureLocation: TestSourceLocation?

        public init(
            name: String, className: String, target: String = "", status: Status,
            duration: TimeInterval = 0, message: String? = nil, failureLocation: TestSourceLocation? = nil
        ) {
            self.name = name
            self.className = className
            self.target = target
            self.status = status
            self.duration = duration
            self.message = message
            self.failureLocation = failureLocation
        }
    }

    /// Test runs from `xcresulttool get test-results tests` JSON: the target → suite → case tree,
    /// flattened, intermediate levels of any other kind walked through.
    public static func runResults(from output: Data) throws -> [TestRun] {
        let document = try JSONDecoder().decode(TestResultsDocument.self, from: output)
        var runs: [TestRun] = []
        for node in document.testNodes ?? [] {
            collect(node, target: fallbackName(of: node), suite: nil, runs: &runs)
        }
        return runs.sorted {
            if $0.className == $1.className { return $0.name < $1.name }
            return $0.className < $1.className
        }
    }

    private static func collect(_ node: TestNode, target: String?, suite: String?, runs: inout [TestRun]) {
        let kind = node.nodeType ?? ""
        if kind == "Test Case" {
            guard let name = node.name else { return }
            runs.append(TestRun(
                name: name,
                className: suite ?? target ?? "",
                target: target ?? "",
                status: status(of: node),
                duration: node.seconds ?? 0,
                message: message(of: node),
                failureLocation: failureLocation(of: node)
            ))
            return
        }
        let childSuite: String?
        if kind == "Test Suite", let name = node.name {
            childSuite = className(ofSuite: name)
        } else {
            childSuite = suite
        }
        let childTarget = isTargetLevel(kind) ? (node.name ?? target) : target
        for child in node.children ?? [] {
            collect(child, target: childTarget, suite: childSuite, runs: &runs)
        }
    }

    /// The level carrying the test target: `xcresulttool` reports bundles (`Unit test bundle`,
    /// `UI test bundle`); `Target` stays accepted for older shapes.
    private static func isTargetLevel(_ kind: String) -> Bool {
        kind == "Target" || kind == "Unit test bundle" || kind == "UI test bundle"
    }

    private static func fallbackName(of node: TestNode) -> String? {
        node.nodeType.map(isTargetLevel) ?? false ? node.name : nil
    }

    /// `Module.Class` and `Class` both mean the class: Swift names never contain dots.
    private static func className(ofSuite suite: String) -> String {
        suite.split(separator: ".").last.map(String.init) ?? suite
    }

    private static func status(of node: TestNode) -> TestRun.Status {
        switch node.result {
        case "Passed", "Expected Failure": return .passed
        case "Skipped": return .skipped
        default: return .failed
        }
    }

    private static func message(of node: TestNode) -> String? {
        if let message = node.failureMessage, !message.isEmpty { return message }
        if let message = node.message, !message.isEmpty { return message }
        let summaries = node.failureSummaries?.compactMap(\.message).filter { !$0.isEmpty } ?? []
        if !summaries.isEmpty { return summaries.joined(separator: "\n") }
        return node.children?.first { $0.nodeType == "Failure Message" }?.name
    }

    private static func failureLocation(of node: TestNode) -> TestSourceLocation? {
        for child in node.children ?? [] where child.nodeType == "Failure Message" || child.nodeType == "Source Code Reference" {
            if let location = child.sourceLocation, location.lineNumber > 0 { return location }
            if let location = failureLocation(of: child) { return location }
        }
        return nil
    }

    // MARK: - JSON

    private struct TestResultsDocument: Decodable {
        var testNodes: [TestNode]?
    }

    private struct TestNode: Decodable {
        var nodeType: String?
        var name: String?
        var result: String?
        var children: [TestNode]?
        var failureMessage: String?
        var message: String?
        var failureSummaries: [FailureSummary]?
        var sourceLocation: TestSourceLocation?

        /// Either seconds as a number or a string like `"1.234s"`.
        var seconds: TimeInterval?

        private enum CodingKeys: String, CodingKey {
            case nodeType, name, result, children, failureMessage, message, failureSummaries
            case duration, durationInSeconds, sourceLocation
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            nodeType = try container.decodeIfPresent(String.self, forKey: .nodeType)
            name = try container.decodeIfPresent(String.self, forKey: .name)
            result = try container.decodeIfPresent(String.self, forKey: .result)
            children = try container.decodeIfPresent([TestNode].self, forKey: .children)
            failureMessage = try container.decodeIfPresent(String.self, forKey: .failureMessage)
            message = try container.decodeIfPresent(String.self, forKey: .message)
            failureSummaries = try container.decodeIfPresent([FailureSummary].self, forKey: .failureSummaries)
            sourceLocation = try? container.decodeIfPresent(TestSourceLocation.self, forKey: .sourceLocation)
            let precise: Double?? = try? container.decodeIfPresent(Double.self, forKey: .durationInSeconds)
            let text: String?? = try? container.decodeIfPresent(String.self, forKey: .duration)
            let plain: Double?? = try? container.decodeIfPresent(Double.self, forKey: .duration)
            if let seconds = precise ?? nil {
                self.seconds = seconds
            } else if let duration = text ?? nil {
                self.seconds = Self.seconds(fromDuration: duration)
            } else if let duration = plain ?? nil {
                self.seconds = duration
            } else {
                seconds = nil
            }
        }

        private static func seconds(fromDuration duration: String) -> TimeInterval? {
            let trimmed = duration.trimmingCharacters(in: .whitespaces)
            if trimmed.hasSuffix("s"), let value = Double(trimmed.dropLast()) { return value }
            return Double(trimmed)
        }
    }

    private struct FailureSummary: Decodable {
        var message: String?
    }
}
