import Foundation
import XCTest
@testable import EditorIntelligence
@testable import Penumbra

/// Edit prediction and inline assist: the pure parts (diffing, edit history, prompt building and
/// parsing, the engine's filters) and the inline assist keys. None of this needs a window.
final class EditPredictionTests: XCTestCase {
    // MARK: - LineDiff

    func testCompletingTheCurrentLineIsAPureInsertion() {
        let edits = LineDiff.edits(from: "let x = 1\nprint(x)", to: "let x = 10\nprint(x)")
        XCTAssertEqual(edits, [PredictedEdit(location: 9, length: 0, replacement: "0")])
    }

    func testInsertedAndDeletedLinesKeepTheirLineBreaks() {
        XCTAssertEqual(LineDiff.edits(from: "a\nc", to: "a\nb\nc"), [PredictedEdit(location: 2, length: 0, replacement: "b\n")])
        XCTAssertEqual(LineDiff.edits(from: "a\nb\nc", to: "a\nc"), [PredictedEdit(location: 2, length: 2, replacement: "")])
        // The last line goes with the line break before it.
        XCTAssertEqual(LineDiff.edits(from: "a\nb", to: "a"), [PredictedEdit(location: 1, length: 2, replacement: "")])
        // A line added after the last one brings its own line break.
        XCTAssertEqual(LineDiff.edits(from: "a", to: "a\nb"), [PredictedEdit(location: 1, length: 0, replacement: "\nb")])
    }

    func testSeparateChangesBecomeSeparateEditsInDocumentCoordinates() {
        let edits = LineDiff.edits(from: "a\nb\nc\nd", to: "A\nb\nc\nD", baseOffset: 100)
        XCTAssertEqual(edits, [
            PredictedEdit(location: 100, length: 1, replacement: "A"),
            PredictedEdit(location: 106, length: 1, replacement: "D")
        ])
    }

    func testTrimmingCountsUTF16AndNeverSplitsAnEmoji() {
        let edits = LineDiff.edits(from: "x 😀 y", to: "x 😀 z")
        XCTAssertEqual(edits, [PredictedEdit(location: 5, length: 1, replacement: "z")])
        XCTAssertTrue(LineDiff.edits(from: "same", to: "same").isEmpty)
    }

    func testUnifiedDiffAndChangedLineCount() {
        XCTAssertEqual(
            LineDiff.unifiedDiff(old: "a\nb", new: "a\nc", path: "f.swift"),
            "--- a/f.swift\n+++ b/f.swift\n@@ @@\n a\n-b\n+c\n"
        )
        XCTAssertEqual(LineDiff.changedLineCount(old: "a\nb", new: "a\nc"), 2)
        XCTAssertEqual(LineDiff.changedLineCount(old: "a\nb", new: "a\nb"), 0)
    }

    // MARK: - Edit history

    func testTypingAWordMakesOneEventAndUndoingItRemovesIt() {
        var recorder = EditHistoryRecorder()
        recorder.capture(path: "f", start: 0, text: "let a = 1\nlet b = 2")
        XCTAssertTrue(recorder.noteChange(location: 9, length: 0, replacement: "0"))
        XCTAssertTrue(recorder.noteChange(location: 10, length: 0, replacement: "0"))
        XCTAssertEqual(recorder.events, [EditHistoryEvent(path: "f", location: 0, oldText: "let a = 1", newText: "let a = 100")])

        recorder.noteChange(location: 10, length: 1, replacement: "")
        recorder.noteChange(location: 9, length: 1, replacement: "")
        XCTAssertTrue(recorder.events.isEmpty, "Typing and then deleting the same text leaves no edit")
    }

    func testChangesBeforeTheShadowMoveEverythingAndChangesAfterItAskForARecapture() {
        var recorder = EditHistoryRecorder()
        recorder.capture(path: "f", start: 100, text: "abc")
        recorder.noteChange(location: 101, length: 0, replacement: "X")
        XCTAssertEqual(recorder.events.first?.location, 100)

        XCTAssertTrue(recorder.noteChange(location: 0, length: 0, replacement: "12345"))
        XCTAssertEqual(recorder.shadowRange, NSRange(location: 105, length: 4))
        XCTAssertEqual(recorder.events.first?.location, 105)

        XCTAssertFalse(recorder.noteChange(location: 500, length: 0, replacement: "z"), "A change after the shadow is not recorded")
        XCTAssertTrue(recorder.hasShadow)
        // The latest event is closed now, so the next change inside the shadow starts a new one.
        XCTAssertTrue(recorder.noteChange(location: 106, length: 0, replacement: "Y"))
        XCTAssertEqual(recorder.events.count, 2)

        XCTAssertFalse(recorder.noteChange(location: 104, length: 3, replacement: ""), "A change across the shadow's edge")
        XCTAssertFalse(recorder.hasShadow)
    }

    func testTheHistoryKeepsOnlyTheNewestEvents() {
        var recorder = EditHistoryRecorder(maxEvents: 2)
        recorder.capture(path: "f", start: 0, text: "a\nb\nc")
        recorder.noteChange(location: 0, length: 0, replacement: "X") // "Xa\nb\nc"
        recorder.noteChange(location: 5, length: 0, replacement: "Y") // "Xa\nb\nYc"
        recorder.noteChange(location: 3, length: 0, replacement: "Z") // "Xa\nZb\nYc"
        XCTAssertEqual(recorder.events, [
            EditHistoryEvent(path: "f", location: 6, oldText: "c", newText: "Yc"),
            EditHistoryEvent(path: "f", location: 3, oldText: "b", newText: "Zb")
        ])
    }

    // MARK: - Prompt

    func testTheExcerptIsTheCaretLineWithTheLinesAroundIt() throws {
        let excerpt = try XCTUnwrap(EditPredictionExcerpt.make(
            window: "a\nb\nc\nd\ne\nf", windowStart: 0, documentLength: 11, cursor: 7, filePath: "f", languageID: nil,
            linesBefore: 1, linesAfter: 1
        ))
        XCTAssertEqual(excerpt.contextBefore, "a\nb\n")
        XCTAssertEqual(excerpt.editableText, "c\nd\ne")
        XCTAssertEqual(excerpt.contextAfter, "\nf")
        XCTAssertEqual(excerpt.editableStart, 4)
        XCTAssertEqual(excerpt.cursorOffset, 3)
    }

    func testAWindowCutMidLineDropsThePartialLines() throws {
        let excerpt = try XCTUnwrap(EditPredictionExcerpt.make(
            window: "xx\nb\nc", windowStart: 10, documentLength: 100, cursor: 15, filePath: "f", languageID: nil
        ))
        XCTAssertEqual(excerpt.contextBefore, "")
        XCTAssertEqual(excerpt.editableText, "b\nc")
        XCTAssertEqual(excerpt.editableStart, 13)
        XCTAssertEqual(excerpt.cursorOffset, 2)
    }

    func testThePromptMarksTheRegionAndTheCaret() {
        let excerpt = EditPredictionExcerpt(
            filePath: "Sources/App.swift", languageID: "swift", contextBefore: "import Foundation\n", editableText: "ab",
            contextAfter: "\n// end", editableStart: 18, cursorOffset: 1
        )
        let events = [EditHistoryEvent(path: "Sources/App.swift", location: 18, oldText: "b", newText: "ab")]
        let prompt = EditPredictionPrompt.userPrompt(excerpt: excerpt, events: events)
        XCTAssertTrue(prompt.contains("## Current file: Sources/App.swift (swift)"))
        XCTAssertTrue(prompt.contains("import Foundation\n<|editable_region_start|>\na<|user_cursor_is_here|>b\n<|editable_region_end|>\n// end"))
        XCTAssertTrue(prompt.contains("```diff\n--- a/Sources/App.swift"))
        XCTAssertTrue(EditPredictionPrompt.userPrompt(excerpt: excerpt, events: []).contains("(none)"))
    }

    func testParsingTheAnswer() {
        let start = EditPredictionPrompt.regionStart
        let end = EditPredictionPrompt.regionEnd
        XCTAssertEqual(EditPredictionPrompt.parse("\(start)\nfoo\nbar\n\(end)"), "foo\nbar")
        XCTAssertEqual(EditPredictionPrompt.parse("Sure:\n\(start)\nx<|user_cursor_is_here|>y\n\(end)\n"), "xy")
        XCTAssertEqual(EditPredictionPrompt.parse("```swift\nfoo\n\(end)\n```"), "foo")
        XCTAssertNil(EditPredictionPrompt.parse("\(start)\nfoo, cut off"), "An answer without the end marker is incomplete")
    }

    // MARK: - Engine

    func testTheEngineFiltersAnswersWorthNothing() {
        let excerpt = EditPredictionExcerpt(
            filePath: "f", languageID: nil, contextBefore: "", editableText: "let a = 1\nlet b = 2", contextAfter: "",
            editableStart: 0, cursorOffset: 9
        )
        let start = EditPredictionPrompt.regionStart
        let end = EditPredictionPrompt.regionEnd
        func predict(_ region: String, events: [EditHistoryEvent] = [], limits: EditPredictionEngine.Limits = .init()) -> EditPrediction? {
            EditPredictionEngine.prediction(from: "\(start)\n\(region)\n\(end)", excerpt: excerpt, cursor: 9, events: events, limits: limits)
        }
        XCTAssertNil(predict("let a = 1\nlet b = 2"), "Unchanged")
        XCTAssertNil(EditPredictionEngine.prediction(from: "No idea.", excerpt: excerpt, cursor: 9, events: []), "Malformed")
        var tight = EditPredictionEngine.Limits()
        tight.maxChangedLines = 1
        XCTAssertNil(predict("let a = 2\nlet b = 3", limits: tight), "Too many changed lines")
        // The user just deleted "2" after "1"; putting it back is not a prediction.
        let deletion = EditHistoryEvent(path: "f", location: 0, oldText: "let a = 12", newText: "let a = 1")
        XCTAssertNil(predict("let a = 12\nlet b = 2", events: [deletion]))

        let prediction = predict("let a = 1\nlet b = 1")
        XCTAssertEqual(prediction?.edits, [PredictedEdit(location: 18, length: 1, replacement: "1")])
        XCTAssertEqual(prediction?.rewrittenEditableText, "let a = 1\nlet b = 1")
        XCTAssertEqual(prediction?.primaryEdit?.location, 18)
        XCTAssertNil(prediction?.insertionAtCursor)
    }

    func testTheEnginePredictsAnEditBelowTheCaret() async throws {
        let text = "func greet(name: String) {\n    print(nme)\n}\n"
        let fixed = "func greet(name: String) {\n    print(name)\n}\n"
        let typo = (text as NSString).range(of: "nme").location
        let model = FakeModel(answer: "\(EditPredictionPrompt.regionStart)\n\(fixed)\n\(EditPredictionPrompt.regionEnd)")
        let engine = EditPredictionEngine(model: model, debounceInterval: 0)
        let prediction = await engine.predict(document: makeDocument(text), cursor: typo + 3, filePath: "a.swift", events: [])
        let result = try XCTUnwrap(prediction)
        XCTAssertEqual(result.edits, [PredictedEdit(location: typo + 1, length: 0, replacement: "a")])
        XCTAssertNil(result.insertionAtCursor, "The edit is not at the caret, so it is shown as an edit, not ghost text")
    }

    func testAnInsertionAtTheCaretIsGhostText() async throws {
        let text = "let total = pri"
        let model = FakeModel(answer: "\(EditPredictionPrompt.regionStart)\nlet total = price * quantity\n\(EditPredictionPrompt.regionEnd)")
        let engine = EditPredictionEngine(model: model, debounceInterval: 0)
        let prediction = await engine.predict(document: makeDocument(text), cursor: 15, filePath: "a.swift", events: [])
        XCTAssertEqual(try XCTUnwrap(prediction).insertionAtCursor, "ce * quantity")
    }

    func testANewRequestCancelsTheOneWaiting() async {
        let model = FakeModel(answer: "\(EditPredictionPrompt.regionStart)\nab\n\(EditPredictionPrompt.regionEnd)")
        let engine = EditPredictionEngine(model: model, debounceInterval: 0.5)
        let document = makeDocument("a")
        let first = Task { await engine.predict(document: document, cursor: 1, filePath: "a", events: []) }
        try? await Task.sleep(for: .milliseconds(100))
        let second = await engine.predict(document: document, cursor: 1, filePath: "a", events: [])
        let superseded = await first.value
        XCTAssertNil(superseded)
        XCTAssertEqual(second?.insertionAtCursor, "b")
    }

    func testAFailingModelGivesNoPrediction() async {
        let engine = EditPredictionEngine(model: FakeModel(answer: nil), debounceInterval: 0)
        let prediction = await engine.predict(document: makeDocument("a"), cursor: 1, filePath: "a", events: [])
        XCTAssertNil(prediction)
    }

    // MARK: - Line breaks

    func testLineBreaksAreFoundAndNormalized() {
        XCTAssertEqual(LineBreaks.detect(in: "a\r\nb"), "\r\n")
        XCTAssertEqual(LineBreaks.detect(in: "a\rb"), "\r")
        XCTAssertEqual(LineBreaks.detect(in: "a\nb\r\n"), "\n", "The first break decides")
        XCTAssertNil(LineBreaks.detect(in: "ab"))
        XCTAssertEqual(LineBreaks.detect(inAnyOf: ["one line", "y\r\nz"]), "\r\n")
        XCTAssertEqual(LineBreaks.detect(inAnyOf: ["one line"]), "\n")
        XCTAssertEqual(LineBreaks.normalized("a\r\nb\rc\nd"), "a\nb\nc\nd")
        XCTAssertEqual(LineBreaks.converted("a\nb\n", to: "\r\n"), "a\r\nb\r\n")
        XCTAssertEqual(LineBreaks.converted("a\nb", to: "\n"), "a\nb")
    }

    func testTheOffsetMapPointsBackIntoTheOriginalText() {
        XCTAssertNil(LineBreaks.offsetMap(from: "a\nb"), "Without \\r the offsets are the same")
        XCTAssertEqual(LineBreaks.offsetMap(from: "a\r\nb"), [0, 1, 3, 4])
        XCTAssertEqual(LineBreaks.offsetMap(from: "a\rb"), [0, 1, 2, 3])
    }

    func testLinesKeepACarriageReturnInsideTheLine() {
        XCTAssertEqual(LineDiff.lines("a\r\nb"), ["a\r", "b"])
        XCTAssertEqual(LineDiff.lines("a\nb\n"), ["a", "b", ""])
    }

    func testTheExcerptOfAWindowsFileKeepsItsBreaks() throws {
        let window = "a\r\nb\r\nc\r\nd\r\ne"
        // A caret between \r and \n is on the line before the break.
        for cursor in [7, 8] {
            let excerpt = try XCTUnwrap(EditPredictionExcerpt.make(
                window: window, windowStart: 0, documentLength: 13, cursor: cursor, filePath: "f", languageID: nil,
                linesBefore: 1, linesAfter: 1
            ))
            XCTAssertEqual(excerpt.contextBefore, "a\r\n")
            XCTAssertEqual(excerpt.editableText, "b\r\nc\r\nd")
            XCTAssertEqual(excerpt.contextAfter, "\r\ne")
            XCTAssertEqual(excerpt.editableStart, 3)
            XCTAssertEqual(excerpt.cursorOffset, 4)
        }
    }

    func testAPredictionInAWindowsFileLandsOnTheOriginalOffsetsWithItsBreaks() {
        let excerpt = EditPredictionExcerpt(
            filePath: "f", languageID: nil, contextBefore: "", editableText: "let a = 1\r\nlet b = 2", contextAfter: "",
            editableStart: 100, cursorOffset: 9
        )
        let start = EditPredictionPrompt.regionStart
        let end = EditPredictionPrompt.regionEnd
        func predict(_ region: String) -> EditPrediction? {
            EditPredictionEngine.prediction(from: "\(start)\n\(region)\n\(end)", excerpt: excerpt, cursor: 109, events: [])
        }
        XCTAssertNil(predict("let a = 1\nlet b = 2"), "The model's \\n answer is the same text")
        XCTAssertEqual(predict("let a = 1\nlet b = 1")?.edits, [PredictedEdit(location: 119, length: 1, replacement: "1")])
        XCTAssertEqual(
            predict("let a = 1\nlet c = 3\nlet b = 2")?.edits,
            [PredictedEdit(location: 111, length: 0, replacement: "let c = 3\r\n")]
        )
        // Deleting the last line takes the whole \r\n before it.
        XCTAssertEqual(predict("let a = 1")?.edits, [PredictedEdit(location: 109, length: 11, replacement: "")])
    }

    // MARK: - Inline assist

    func testTheInlineAssistAnswerIsCleanedToFitTheSelection() {
        XCTAssertEqual(InlineAssistPrompt.replacement(from: "```swift\nlet a = 1\n```", selection: "let a = 0"), "let a = 1")
        // The selection started after the indentation, so the model's indentation is dropped.
        XCTAssertEqual(InlineAssistPrompt.replacement(from: "\n    return x\n", selection: "return y"), "return x")
        // A selection of whole lines keeps its final line break.
        XCTAssertEqual(InlineAssistPrompt.replacement(from: "  foo()", selection: "  bar()\n"), "  foo()\n")
    }

    func testTheInlineAssistAnswerUsesTheFilesLineBreaks() {
        XCTAssertEqual(InlineAssistPrompt.replacement(from: "a\nb", selection: "x\r\ny", lineBreak: "\r\n"), "a\r\nb")
        XCTAssertEqual(InlineAssistPrompt.replacement(from: "a\r\nb", selection: "x"), "a\nb")
        XCTAssertEqual(
            InlineAssistPrompt.replacement(from: "  foo()", selection: "  bar()\r\n", lineBreak: "\r\n"), "  foo()\r\n",
            "A selection of whole lines keeps its final break, in the file's style"
        )
    }

    func testAStreamingAnswerShowsOnlyItsWholeLines() {
        XCTAssertNil(InlineAssistPrompt.partialReplacement(from: "let a", selection: "x"), "No whole line yet")
        XCTAssertNil(InlineAssistPrompt.partialReplacement(from: "```swift\nlet a", selection: "x"), "Only the fence so far")
        XCTAssertEqual(InlineAssistPrompt.partialReplacement(from: "```swift\nlet a = 1\nlet b", selection: "x"), "let a = 1")
        XCTAssertEqual(
            InlineAssistPrompt.partialReplacement(from: "  foo()\n  bar()\n  ba", selection: "  a\r\n  b\r\n", lineBreak: "\r\n"),
            "  foo()\r\n  bar()\r\n"
        )
    }

    func testInlineAssistContextIsCutToWholeLines() {
        let text = "l1\nl2\nSEL\nl4\nl5" as NSString
        let context = InlineAssistRequest.context(
            selection: NSRange(location: 6, length: 3), documentLength: text.length, maxBefore: 4, maxAfter: 4
        ) { location, length in
            text.substring(with: NSRange(location: location, length: length))
        }
        XCTAssertEqual(context.before, "l2\n")
        XCTAssertEqual(context.after, "\nl4")
    }

    func testTheInlineAssistPromptSaysWhetherThereIsASelection() {
        let request = InlineAssistRequest(
            filePath: "a.swift", languageID: "swift", instruction: "Make it async", selection: "", contextBefore: "x", contextAfter: "y"
        )
        let prompt = InlineAssistPrompt.userPrompt(request)
        XCTAssertTrue(prompt.contains("nothing is selected"))
        XCTAssertTrue(prompt.contains("Instruction: Make it async"))
    }

    func testInlineAssistKeys() {
        let controlReturn = KeyStroke(KeyChord(code: 0x24, .control))
        for keymap in [Keymap.default_, .sublime, .vsCode] {
            XCTAssertEqual(keymap.action(for: controlReturn), .inlineAssist)
        }
        // ⌃↩ is Send HTTP Request in the IntelliJ menus.
        XCTAssertNil(Keymap.intelliJ.action(for: controlReturn))
        XCTAssertEqual(Keymap.intelliJ.action(for: KeyStroke(KeyChord("\\", .control))), .inlineAssist)
    }
}

private struct FakeModel: AITextStreamingModel {
    struct Failure: Error {}

    /// `nil` fails the request.
    let answer: String?

    func stream(system: String, prompt: String, maxOutputTokens: Int) -> AsyncThrowingStream<String, Error> {
        let answer = answer
        return AsyncThrowingStream { continuation in
            if let answer {
                // Stream in two pieces, as a real model would.
                let middle = answer.index(answer.startIndex, offsetBy: answer.count / 2)
                continuation.yield(String(answer[..<middle]))
                continuation.yield(String(answer[middle...]))
                continuation.finish()
            } else {
                continuation.finish(throwing: Failure())
            }
        }
    }
}

private func makeDocument(_ text: String) -> Document {
    let position = TextPosition(line: 0, column: 0, utf16Offset: 0)
    return Document(
        displayName: "test",
        contentSnapshot: TextSnapshot(version: 0, text: text),
        selection: Selection(range: TextRange(start: position, end: position)),
        cursor: Cursor(position: position),
        viewport: Viewport(x: 0, y: 0, width: 100, height: 100),
        languageIdentifier: "swift"
    )
}
