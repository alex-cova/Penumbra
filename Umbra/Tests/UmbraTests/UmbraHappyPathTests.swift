import AppKit
import EditorIntelligence
import Penumbra
import SwiftUI
@testable import Umbra
import XCTest

/// The journey a person takes in a Swift package, through a real window's workspace: open the
/// folder, edit a file with completion, see a mistake reported and gone again, save, run the
/// program and run its tests. Each feature has tests of its own; this one is for the joins
/// between them.
///
/// It builds with the real `swift`, needs no network and no server, and is skipped without a toolchain.
@MainActor
final class UmbraHappyPathTests: XCTestCase, @unchecked Sendable {
    // Made in `setUp`, after session persistence is off.
    // swiftlint:disable implicitly_unwrapped_optional
    private var root: URL!
    private var workspace: IDEWorkspace!
    private var window: NSWindow!
    // swiftlint:enable implicitly_unwrapped_optional

    override func setUp() async throws {
        try await super.setUp()
        try XCTSkipUnless(
            FileManager.default.isExecutableFile(atPath: "/usr/bin/swift"), "No Swift toolchain on this machine")
        IDEWorkspace.isSessionPersistenceEnabled = false
        // `IDERootView` bootstraps the workspace again when it appears, and on a machine that never
        // finished the guide that would put it over the editor.
        IDEWorkspace.suppressesFirstRunGuide = true
        // The real path: the build reports files under it, and the editor must agree on the name.
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("umbra-happy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        root = URL(fileURLWithPath: realPath(directory.path), isDirectory: true)
        try writePackage()
        // Trust is what a person grants in the sheet; under XCTest the store is a temporary one.
        IDESharedServices.shared.swiftPMTrust.setTrusted(true, for: root)
        workspace = IDEWorkspace()
        workspace.bootstrap()
        // The editor only does its work in a window; this one is off the screen.
        window = NSWindow(
            contentRect: NSRect(x: -4_000, y: -4_000, width: 1_200, height: 800),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(
            rootView: IDERootView().environment(workspace).frame(minWidth: 960, minHeight: 640))
        window.orderFront(nil)
    }

    override func tearDown() async throws {
        workspace?.run.stopRunning()
        window?.contentView = nil
        window?.close()
        window = nil
        workspace?.teardown()
        workspace = nil
        if let root {
            IDESharedServices.shared.swiftPMTrust.setTrusted(false, for: root)
            try? FileManager.default.removeItem(at: root)
        }
        IDEWorkspace.suppressesFirstRunGuide = false
        IDEWorkspace.isSessionPersistenceEnabled = true
        try await super.tearDown()
    }

    func testOpenEditCompleteDiagnoseSaveRunAndTest() async throws {
        let main = root.appendingPathComponent("Sources/Hello/main.swift")

        // Open the folder, then the program's entry point.
        workspace.openProjectFolder(root)
        await workspace.intelligenceServices.swiftSupport.waitForIndex()
        await workspace.openDocument(from: main)
        let host = workspace.host(for: workspace.workbench.activePane.id)
        let textView = host.textView
        try await require("the file is in the editor") { textView.text.contains("let greeter") }
        let controller = try XCTUnwrap(host.intelligenceController)

        // Type a call and let completion finish the member; with one candidate it is inserted at once.
        textView.selectedRange = NSRange(location: textView.text.utf16.count, length: 0)
        type("print(greeter.gree", into: textView)
        controller.triggerCompletion()
        try await require("completion inserts the method") { textView.text.contains("greeter.greeting()") }
        // The closing parenthesis was typed for us; go past it to the next line.
        textView.selectedRange = NSRange(location: textView.text.utf16.count, length: 0)
        type("\n", into: textView)
        XCTAssertEqual(textView.text, "let greeter = Greeter(name: \"Umbra\")\nprint(greeter.greeting())\n")

        // A mistake is reported in the Problems panel, and goes away when it is fixed.
        type("greeter.shout()\n", into: textView)
        try await require("the missing member is reported") { self.errors(in: main).contains { $0.contains("shout") } }
        replaceLastLine(of: textView, with: "")
        try await require("the report goes away") { self.errors(in: main).isEmpty }

        // Save.
        let saved = await workspace.saveActiveDocument()
        XCTAssertTrue(saved)
        XCTAssertEqual(try String(contentsOf: main, encoding: .utf8), textView.text)

        // Run: build, then the program's output in the Run tab.
        try await require("Run is offered") { self.workspace.runEligibility.runFileCanRun }
        workspace.run.runActiveFile()
        try await require("the program prints", seconds: 400) {
            self.workspace.runs.sessions.contains { $0.log.plainText.contains("Hello, Umbra") }
        }

        // Test: the same button on a test file runs its tests into Test Results.
        await workspace.openDocument(from: root.appendingPathComponent("Tests/HelloTests/GreeterTests.swift"))
        try await require("the test file is the one to run") {
            self.workspace.runEligibility.runFileURL?.lastPathComponent == "GreeterTests.swift"
                && self.workspace.runEligibility.runFileCanRun
        }
        workspace.run.runActiveFile()
        try await require("the test passes", seconds: 400) { self.workspace.testResults.passedCount == 1 }
        XCTAssertEqual(workspace.testResults.failedCount, 0)
    }

    // MARK: Helpers

    private func writePackage() throws {
        try write("Package.swift", """
        // swift-tools-version: 6.0
        import PackageDescription

        let package = Package(
            name: "Hello",
            targets: [
                .executableTarget(name: "Hello"),
                .testTarget(name: "HelloTests", dependencies: ["Hello"]),
            ]
        )
        """)
        try write("Sources/Hello/Greeter.swift", """
        struct Greeter {
            var name: String

            func greeting() -> String {
                "Hello, \\(name)"
            }
        }
        """)
        try write("Sources/Hello/main.swift", """
        let greeter = Greeter(name: "Umbra")

        """)
        try write("Tests/HelloTests/GreeterTests.swift", """
        import Testing
        @testable import Hello

        @Test func greetsByName() {
            #expect(Greeter(name: "a").greeting() == "Hello, a")
        }
        """)
    }

    private func write(_ path: String, _ text: String) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    private func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else {
            return path
        }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Key by key, as typing arrives.
    private func type(_ text: String, into textView: TextView) {
        for character in text { textView.insertText(String(character)) }
    }

    private func replaceLastLine(of textView: TextView, with line: String) {
        let text = textView.text as NSString
        let end = text.hasSuffix("\n") ? text.length - 1 : text.length
        let previousBreak = text.range(of: "\n", options: .backwards, range: NSRange(location: 0, length: end))
        let start = previousBreak.location == NSNotFound ? 0 : previousBreak.location + 1
        textView.selectedRange = NSRange(location: start, length: text.length - start)
        textView.insertText(line)
    }

    private func errors(in url: URL) -> [String] {
        workspace.problems.editorDiagnostics
            .filter { $0.key.lastPathComponent == url.lastPathComponent }
            .flatMap(\.value)
            .filter { $0.severity == .error }
            .map(\.message)
    }

    private func require(
        _ what: String, seconds: Double = 30, file: StaticString = #filePath, line: UInt = #line,
        _ condition: @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else {
                let output = workspace.runs.sessions.map(\.log.plainText).joined(separator: "\n")
                XCTFail("Timed out: \(what)\n\(workspace.testResults.summaryMessage ?? "")\n\(output)", file: file, line: line)
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }
}
