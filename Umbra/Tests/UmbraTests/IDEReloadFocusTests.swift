import AppKit
@testable import Penumbra
import SwiftUI
@testable import Umbra
import XCTest

/// Work that finishes on its own must not take the keyboard: a file the agent or git rewrote reloads
/// in its tab while the user types somewhere else.
@MainActor
final class IDEReloadFocusTests: XCTestCase, @unchecked Sendable {
    // Made in `setUp`, after session persistence is off.
    // swiftlint:disable implicitly_unwrapped_optional
    private var root: URL!
    private var file: URL!
    private var workspace: IDEWorkspace!
    private var window: NSWindow!
    private var textView: TextView!
    private var field: NSTextField!
    // swiftlint:enable implicitly_unwrapped_optional

    override func setUp() async throws {
        try await super.setUp()
        IDEWorkspace.isSessionPersistenceEnabled = false
        // `IDERootView` bootstraps the workspace again when it appears, and on a machine that never
        // finished the guide that would put it over the editor.
        IDEWorkspace.suppressesFirstRunGuide = true
        root = FileManager.default.temporaryDirectory.appendingPathComponent("umbra-focus-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        file = root.appendingPathComponent("notes.txt")
        try "before".write(to: file, atomically: true, encoding: .utf8)
        workspace = IDEWorkspace()
        workspace.bootstrap()
        window = NSWindow(contentRect: NSRect(x: -4_000, y: -4_000, width: 1_200, height: 900),
                          styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 1_200, height: 900))
        let hosting = NSHostingView(rootView: IDERootView().environment(workspace).frame(minWidth: 960, minHeight: 640))
        hosting.frame = NSRect(x: 0, y: 0, width: 1_200, height: 860)
        field = NSTextField(frame: NSRect(x: 0, y: 870, width: 300, height: 24))
        content.addSubview(hosting)
        content.addSubview(field)
        window.contentView = content
        window.orderFront(nil)
        await workspace.openDocument(from: file)
        textView = workspace.host(for: workspace.workbench.activePane.id).textView
        await waitForCondition("the file is shown") { self.textView.text == "before" && self.textView.window != nil }
    }

    override func tearDown() async throws {
        window?.contentView = nil
        window?.close()
        workspace?.teardown()
        try? FileManager.default.removeItem(at: root)
        (window, workspace, textView, field) = (nil, nil, nil, nil)
        IDEWorkspace.suppressesFirstRunGuide = false
        IDEWorkspace.isSessionPersistenceEnabled = true
        try await super.tearDown()
    }

    func testAReloadLeavesTheKeyboardInTheFieldBeingTypedIn() async throws {
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor())
        try await reload("after")
        XCTAssertTrue(window.firstResponder === editor)
    }

    func testAReloadLeavesTheKeyboardInTheEditorThatHadIt() async throws {
        XCTAssertTrue(textView.focusTextInput())
        let responder = window.firstResponder
        try await reload("after")
        XCTAssertTrue(window.firstResponder === responder)
    }

    private func reload(_ text: String) async throws {
        try text.write(to: file, atomically: true, encoding: .utf8)
        let document = try XCTUnwrap(workspace.workbench.activePane.selectedDocument)
        try await workspace.reloadDocumentFromDisk(document)
        await waitForCondition("the new text is shown") { self.textView.text == text }
    }
}
