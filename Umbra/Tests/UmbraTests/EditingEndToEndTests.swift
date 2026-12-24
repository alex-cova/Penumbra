import AppKit
@testable import Penumbra
import SwiftUI
@testable import Umbra
import XCTest

/// The checks of `docs/audit/text-editing/07-FINAL_VERIFICATION.md` in Umbra's own editor: a workspace in a
/// window, a Java file opened from disk, the IntelliJ keymap, and mouse and key events sent through the window.
///
/// Set `UMBRA_EDITING_SHOTS` to a folder to also write the text the editor drew after each check (not carets or
/// selection highlights, which are separate views).
@MainActor
final class EditingEndToEndTests: XCTestCase, @unchecked Sendable {
    // Made in `setUp`, after session persistence is off.
    // swiftlint:disable implicitly_unwrapped_optional
    private var root: URL!
    private var workspace: IDEWorkspace!
    private var window: NSWindow!
    private var textView: TextView!
    // swiftlint:enable implicitly_unwrapped_optional
    private var savedKeymap: Any?
    private var savedWrapLines = false
    private var savedPasteboard: [NSPasteboardItem] = []
    /// The view that took the last press.
    private var pressedView: NSView?

    private static let wide = "String wide = \"" + (1 ..< 90).map { "word\($0)" }.joined(separator: " ") + "\";"
    private static let source = """
    class EditingCheck {
        // one two three four five
        // six seven eight nine ten
        int before = 1;
        void folded() {
            int hidden1 = 1;
            int hidden2 = 2;
        }
        int after = 1;
        \(wide)
        //      aaaaaaaaaaaaX
        //\t\ttab tab tab tab
        //  中文中文中文中文中文中文
        //  😀😀😀 emoji 😀😀😀 emoji
        // apple 1
        // apple 2
        // apple 3
        // piece one
        // piece two
        // still two
        // -> a
        // -> b
        // -> c
    }

    """

    override func setUp() async throws {
        try await super.setUp()
        IDEWorkspace.isSessionPersistenceEnabled = false
        // `IDERootView` bootstraps the workspace again when it appears, and on a machine that never
        // finished the guide that would put it over the editor.
        IDEWorkspace.suppressesFirstRunGuide = true
        savedKeymap = UserDefaults.standard.object(forKey: "com.umbra.editor.keymapPreset")
        savedWrapLines = IDEPreferences.shared.wrapLines
        IDEPreferences.shared.wrapLines = false
        savedPasteboard = (NSPasteboard.general.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for type in item.types { item.data(forType: type).map { _ = copy.setData($0, forType: type) } }
            return copy
        }
        root = FileManager.default.temporaryDirectory.appendingPathComponent("umbra-editing-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("EditingCheck.java")
        try Self.source.write(to: file, atomically: true, encoding: .utf8)
        workspace = IDEWorkspace()
        workspace.bootstrap()
        // Off the screen: the editor only does its work in a window.
        window = NSWindow(contentRect: NSRect(x: -4_000, y: -4_000, width: 1_200, height: 900),
                          styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: IDERootView().environment(workspace).frame(minWidth: 960, minHeight: 640))
        window.orderFront(nil)
        await workspace.openDocument(from: file)
        textView = workspace.host(for: workspace.workbench.activePane.id).textView
        textView.keymap = .intelliJ
        await waitForCondition("the file is laid out") { self.textView.text == Self.source && self.textView.window != nil && self.textView.bounds.width > 400 }
        textView.layoutIfNeeded()
        XCTAssertTrue(textView.focusTextInput())
    }

    override func tearDown() async throws {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects(savedPasteboard)
        UserDefaults.standard.set(savedKeymap, forKey: "com.umbra.editor.keymapPreset")
        window?.contentView = nil
        window?.close()
        workspace?.teardown()
        try? FileManager.default.removeItem(at: root)
        (window, workspace, textView, pressedView) = (nil, nil, nil, nil)
        IDEWorkspace.suppressesFirstRunGuide = false
        IDEPreferences.shared.wrapLines = savedWrapLines
        IDEWorkspace.isSessionPersistenceEnabled = true
        try await super.tearDown()
    }

    // MARK: - The checks

    func test1DragsAfterDoubleAndTripleClickSelectWholeWordsAndLines() {
        let three = range("three")
        press(three.location + 2, clicks: 2)
        drag(to: range("five").location + 2)
        XCTAssertEqual(selected, ["three four five"])
        drag(to: range("one").location + 1)
        XCTAssertEqual(selected, ["one two three"])
        shot("1-word-drag")
        release(range("one").location + 1)

        press(three.location, clicks: 3)
        drag(to: range("seven").location)
        release(range("seven").location)
        XCTAssertTrue(selected[0].contains("// one two three four five\n") && selected[0].contains("six seven eight nine ten"), "\(selected)")
    }

    func test2OptionClickAddsAndRemovesACaret() {
        let places = ["before", "folded", "after"].map { range($0).upperBound }
        click(places[0])
        click(places[1], .option)
        click(places[2], .option)
        XCTAssertEqual(carets, places)
        shot("2-three-carets")
        click(places[1], .option)
        XCTAssertEqual(carets, [places[0], places[2]])
        type("Z")
        XCTAssertTrue(textView.text.contains("int beforeZ =") && textView.text.contains("int afterZ =") && textView.text.contains("void folded()"))
    }

    func test3AColumnOverAFoldLeavesTheHeaderAndHiddenLinesAlone() async {
        await waitForCondition("the method can fold") { self.textView.foldRegionStates.contains { $0.headerRow == 4 } }
        click(range("folded").location)
        key("-", 0x1B, .command)
        await waitForCondition("⌘- folds the method") { self.textView.foldRegionStates.contains { $0.headerRow == 4 && $0.isCollapsed } }
        textView.layoutIfNeeded()
        let start = range("    int before").location
        let end = range("    int after").location + 8
        press(start, flags: .option)
        drag(to: end, .option)
        release(end, .option)
        shot("3-column-over-fold")
        XCTAssertFalse(selected.joined().contains("hidden"), "\(selected)")
        key("\u{7F}", 0x33)
        XCTAssertTrue(textView.text.contains("\n folded() {\n        int hidden1 = 1;\n        int hidden2 = 2;\n"), textView.text)
        XCTAssertTrue(textView.text.contains("\nbefore = 1;\n") && textView.text.contains("\nafter = 1;\n"), textView.text)
        undo()
        XCTAssertEqual(textView.text, Self.source)
    }

    func test3BADragPastTheRightEdgeScrollsWhileHeld() async {
        XCTAssertFalse(textView.isLineWrappingEnabled)
        let start = range("wide").location
        press(start)
        let outside = NSPoint(x: textView.convert(textView.bounds, to: nil).maxX + 60, y: windowPoint(start).y)
        send(.leftMouseDragged, at: outside)
        // The timer follows the real pointer, which a test must not move; its tick is given the point instead.
        for _ in 0 ..< 10 { input.dragAutoscrollTick(pointer: { self.input.convert(outside, from: nil) }) }
        XCTAssertGreaterThan(textView.contentOffset.x, 100)
        XCTAssertGreaterThan(textView.selectedRange.length, 100)
        XCTAssertTrue(Self.wide.contains(selected[0]), "one line only: \(selected)")
        shot("3b-scrolled-sideways")
        send(.leftMouseUp, at: outside)
    }

    func test4UpAndDownKeepThePlaceOnScreen() {
        let start = range("aX").location + 1
        click(start)
        let x = textView.caretRect(at: start).minX
        for _ in 0 ..< 3 {
            key("\u{F701}", 0x7D)
            let caret = textView.selectedRange.location
            // At most half of the widest glyph here, an emoji, away.
            XCTAssertEqual(textView.caretRect(at: caret).minX, x, accuracy: 11, "row \(textView.textLocation(at: caret)?.lineNumber ?? -1)")
        }
        shot("4-down-three-rows")
        for _ in 0 ..< 3 { key("\u{F700}", 0x7E) }
        XCTAssertEqual(textView.selectedRange, NSRange(location: start, length: 0))
    }

    func test5OccurrencesContinueAroundTheEndAndUndoRestoresThem() {
        let second = range("apple 2")
        press(second.location + 2, clicks: 2)
        release(second.location + 2)
        XCTAssertEqual(selected, ["apple"])
        key("g", 0x05, .control)
        XCTAssertEqual(textView.selectedRange.location, range("apple 3").location)
        key("g", 0x05, .control)
        XCTAssertEqual(textView.selectedRange.location, range("apple 1").location, "around the end")
        key("g", 0x05, .control)
        XCTAssertEqual(selected, ["apple", "apple", "apple"])
        XCTAssertTrue(textView.bounds.intersects(textView.caretRectInViewport(at: textView.selectedRange.location)), "in view")
        shot("5-occurrences")
        type("pear")
        XCTAssertEqual(textView.text, Self.source.replacingOccurrences(of: "apple", with: "pear"))
        undo()
        XCTAssertEqual(textView.text, Self.source)
        XCTAssertEqual(selected, ["apple", "apple", "apple"])
    }

    func test6EachCaretGetsItsOwnCopiedPiece() {
        // Three carets grown to the same length; the second one crosses a line break.
        let starts = [range("one two").location, range("piece two").location, range("eight").location]
        click(starts[0])
        click(starts[1], .option)
        click(starts[2], .option)
        for _ in 0 ..< 12 { key("\u{F703}", 0x7C, .shift) }
        let pieces = selected
        // Indexed below: a short array must fail this test, not end the process and the 4,000 tests after it.
        guard pieces.count == 3 else {
            return XCTFail("three carets were placed, but the selections are \(pieces)")
        }
        XCTAssertEqual(pieces.filter { $0.contains("\n") }.count, 1, "\(pieces)")
        menuAction("copy:")

        let targets = ["-> a", "-> b", "-> c"].map { range($0).upperBound }
        click(targets[0])
        click(targets[1], .option)
        click(targets[2], .option)
        menuAction("paste:")
        for (target, piece) in zip(["a", "b", "c"], pieces) {
            XCTAssertTrue(textView.text.contains("-> \(target)\(piece)\n"), "\(target) got its own piece: \(textView.text)")
        }
        shot("6-pasted-pieces")
        undo()
        XCTAssertEqual(textView.text, Self.source)

        click(targets[0])
        menuAction("paste:")
        XCTAssertTrue(textView.text.contains(pieces[0]) && textView.text.contains(pieces[2]) && textView.text != Self.source)
    }

    /// What an input method sends, not an input method.
    func test7CompositionReachesEveryCaret() {
        let targets = ["-> a", "-> b", "-> c"].map { range($0).upperBound }
        click(targets[0])
        click(targets[1], .option)
        click(targets[2], .option)
        let none = NSRange(location: NSNotFound, length: 0)
        for step in ["k", "か", "かn", "かんじ"] {
            input.setMarkedText(step, selectedRange: NSRange(location: step.utf16.count, length: 0), replacementRange: none)
            XCTAssertEqual(textView.text.components(separatedBy: step + "\n").count, 4, step)
        }
        shot("7-composing")
        input.insertText("漢字", replacementRange: none)
        for target in ["a", "b", "c"] { XCTAssertTrue(textView.text.contains("-> \(target)漢字\n")) }
        XCTAssertFalse(input.hasMarkedText())
        undo()
        XCTAssertEqual(textView.text, Self.source)
    }

    // MARK: - Driving the window

    private var input: TextInputView { textView.minimapViewForTesting.lineDataSource! }
    private var carets: [Int] { textView.selectedRanges.map(\.location) }
    private var selected: [String] { textView.selectedRanges.map { (textView.text as NSString).substring(with: $0) } }

    private func range(_ text: String) -> NSRange {
        let found = (textView.text as NSString).range(of: text)
        XCTAssertNotEqual(found.location, NSNotFound, text)
        return found
    }

    private func windowPoint(_ location: Int) -> NSPoint {
        textView.layoutIfNeeded()
        let rect = input.caretRect(at: location)
        return input.convert(NSPoint(x: rect.minX + 1, y: rect.midY), to: nil)
    }

    /// Delivers a mouse event the way the window does: a press goes to the view the hit test finds, and the
    /// drags and the release go to that same view. `NSWindow.sendEvent` would do the same, but on a hosted CI
    /// runner these presses never reached the editor through it, while its key events did.
    private func send(_ type: NSEvent.EventType, at point: NSPoint, clicks: Int = 1, _ flags: NSEvent.ModifierFlags = []) {
        let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                       windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1)!
        if type == .leftMouseDown {
            guard let content = window.contentView, let frameView = content.superview else {
                return XCTFail("the window has no content")
            }
            pressedView = content.hitTest(frameView.convert(point, from: nil))
            XCTAssertTrue(pressedView?.isDescendant(of: textView) == true, """
                the press at \(point) reached \(pressedView.map { String(describing: $0) } ?? "nothing"), not the editor
                """)
        }
        switch type {
        case .leftMouseDown:
            pressedView?.mouseDown(with: event)
        case .leftMouseDragged:
            pressedView?.mouseDragged(with: event)
        case .leftMouseUp:
            pressedView?.mouseUp(with: event)
        default:
            XCTFail("\(type) is not a mouse event these tests send")
        }
    }

    private func press(_ location: Int, clicks: Int = 1, flags: NSEvent.ModifierFlags = []) {
        send(.leftMouseDown, at: windowPoint(location), clicks: clicks, flags)
    }

    private func drag(to location: Int, _ flags: NSEvent.ModifierFlags = []) { send(.leftMouseDragged, at: windowPoint(location), flags) }
    private func release(_ location: Int, _ flags: NSEvent.ModifierFlags = []) { send(.leftMouseUp, at: windowPoint(location), flags) }

    private func click(_ location: Int, _ flags: NSEvent.ModifierFlags = []) {
        press(location, flags: flags)
        release(location, flags)
    }

    private func key(_ characters: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = []) {
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                     windowNumber: window.windowNumber, context: nil, characters: characters,
                                     charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!
        // As the application does: ⌘ keys are offered as key equivalents first.
        if !flags.contains(.command) || !window.performKeyEquivalent(with: event) { window.sendEvent(event) }
        textView.layoutIfNeeded()
    }

    /// What the Edit menu sends; a test process has no main menu to turn ⌘C and ⌘V into it.
    private func menuAction(_ name: String) {
        XCTAssertTrue(window.firstResponder?.tryToPerform(Selector((name)), with: nil) == true, name)
        textView.layoutIfNeeded()
    }

    private func type(_ text: String) { textView.insertText(text) }
    private func undo() { textView.undoManager?.undo() }

    private func shot(_ name: String) {
        guard let folder = ProcessInfo.processInfo.environment["UMBRA_EDITING_SHOTS"] else { return }
        textView.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        let data = textView.captureMetalGlyphSnapshot()?.representation(using: .png, properties: [:])
        XCTAssertNotNil(data, "nothing drawn for \(name)")
        try? data?.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
    }
}
