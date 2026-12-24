import AppKit
@_spi(Benchmarks) @testable import Penumbra
import XCTest

/// Random sequences of editing commands. There is no model of what each command does (the scenario tests say
/// that); this checks what must hold for all of them, in any order: the line index agrees with the text, every
/// selection is valid, one undo puts back the text and the whole selection set, one redo returns to the
/// result, and a command that changes nothing leaves no undo step.
///
/// `FUZZ_SEEDS=<n>` runs more seeds. Seeds that once failed go in `regressionSeeds`.
@MainActor
final class EditingCommandFuzzTests: XCTestCase {
    private static let regressionSeeds: [UInt64] = []
    private static let defaultSeedCount = 30
    private static let stepsPerSeed = 40

    private static let pieces: [String] = [
        "foo", "bar_baz", "Qux", " ", "  ", "    ", "\t", "\n", "\n", "\n", "(", ")", "\"", "{", "}", "// ", ",", "=",
        "é", "e\u{301}", "😀", "👨‍👩‍👧", "👍🏽", "中文", "א", "1"
    ]

    private struct State: Equatable {
        var text: String
        var selections: SelectionSet
    }

    private struct Command {
        let name: String
        let run: (TextView, TextInputView) -> Void

        init(_ name: String, _ run: @escaping (TextView, TextInputView) -> Void) {
            self.name = name
            self.run = run
        }
    }

    private static let commands: [Command] = [
        Command("type x") { view, _ in view.insertText("x") },
        Command("type (") { view, _ in view.insertText("(") },
        Command("type )") { view, _ in view.insertText(")") },
        Command("type 👍🏽") { view, _ in view.insertText("👍🏽") },
        Command("return") { view, _ in view.insertText("\n") },
        Command("start new line") { _, input in input.startNewLine() },
        Command("complete statement") { view, _ in view.completeStatement() },
        Command("backspace") { _, input in input.deleteBackward() },
        Command("forward delete") { _, input in input.deleteForward() },
        Command("delete word back") { _, input in input.deleteWord(backward: true) },
        Command("delete word forward") { _, input in input.deleteWord(backward: false) },
        Command("kill") { _, input in input.killToEndOfParagraph() },
        Command("yank") { _, input in input.yankKilledText() },
        Command("transpose") { _, input in input.transposeCharacters() },
        Command("indent") { view, _ in view.shiftRight() },
        Command("outdent") { view, _ in view.shiftLeft() },
        Command("reindent") { view, _ in view.reindentSelectedLines() },
        Command("move up") { view, _ in view.moveSelectedLinesUp() },
        Command("move down") { view, _ in view.moveSelectedLinesDown() },
        Command("duplicate") { view, _ in view.duplicateSelectedLines() },
        Command("delete lines") { view, _ in view.deleteSelectedLines() },
        Command("join") { _, input in input.joinSelectedLines() },
        Command("sort") { view, _ in view.sortSelectedLinesAscending() },
        Command("reverse") { view, _ in view.reverseSelectedLines() },
        Command("insert line above") { view, _ in view.insertLineAbove() },
        Command("insert line below") { view, _ in view.insertLineBelow() },
        Command("toggle case") { view, _ in view.toggleCase() },
        Command("unwrap") { view, _ in view.unwrapSelection() },
        Command("copy and paste") { _, input in input.copy(nil); input.paste(nil) },
        Command("cut") { _, input in input.cut(nil) }
    ]

    func testEveryCommandUndoesAndRedoesExactly() {
        let count = Int(ProcessInfo.processInfo.environment["FUZZ_SEEDS"] ?? "") ?? Self.defaultSeedCount
        // Stops at the first seed that fails.
        _ = (Self.regressionSeeds + Array(1 ... UInt64(count))).allSatisfy { run(seed: $0) }
    }

    // swiftlint:disable:next function_body_length
    private func run(seed: UInt64) -> Bool {
        var random = FuzzRandom(seed: seed)
        func pick(_ count: Int) -> Int { Int(random.next() % UInt64(count)) }
        let lineEnding: LineEnding = pick(4) == 0 ? .crlf : .lf
        let text = (0 ..< 5 + pick(40)).map { _ in Self.pieces[pick(Self.pieces.count)] }.joined()
            .replacingOccurrences(of: "\n", with: lineEnding.symbol)
        let textView = makeFocusedTextView(text: text)
        textView.lineEndings = lineEnding
        textView.indentStrategy = pick(2) == 0 ? .space(length: 2 + 2 * pick(2)) : .tab(length: 4)
        textView.characterPairs = [BasicCharacterPair(leading: "(", trailing: ")", kind: .bracket)]
        textView.characterPairTrailingComponentDeletionMode = .immediatelyFollowingLeadingComponent
        textView.undoManager?.removeAllActions()
        // swiftlint:disable:next force_cast
        let input = textView.window!.firstResponder as! TextInputView
        defer {
            textView.window?.isReleasedWhenClosed = false
            textView.window?.close()
        }
        var log = ["text \(text.debugDescription)"]
        /// The state before each step undo can go back to.
        var history: [State] = []
        func state() -> State { State(text: textView.text, selections: input.multiSelectionController.current) }
        func fail(_ message: String) -> Bool {
            XCTFail("seed \(seed): \(message)\nops: \(log.first ?? "") … \(log.dropFirst().suffix(8).joined(separator: " | "))")
            return false
        }

        for _ in 0 ..< Self.stepsPerSeed {
            if pick(3) > 0 {
                let boundaries = EditingFuzzTests.graphemeBoundaries(of: textView.text)
                let ranges = (0 ..< 1 + pick(4)).map { _ -> NSRange in
                    let start = boundaries[pick(boundaries.count)]
                    let end = pick(2) == 0 ? start : boundaries[pick(boundaries.count)]
                    return NSRange(location: min(start, end), length: abs(end - start))
                }
                input.applySelectedRanges(ranges, reversed: ranges.map { $0.length > 0 && pick(2) == 0 }, primaryIndex: pick(ranges.count))
            }
            let command = Self.commands[pick(Self.commands.count)]
            let before = state()
            log.append("\(command.name) at \(before.selections.ranges) in \(before.text.debugDescription)")
            let group = input.timedUndoManager.groupNumber
            command.run(textView, input)
            textView.undoManager?.endUndoGrouping()
            let after = state()
            if let problem = Self.problem(in: after, view: textView) {
                return fail(problem)
            }
            // Swapping two equal characters is still a step, but doing nothing is not.
            let addedStep = input.timedUndoManager.groupNumber != group
            let mayRepeatText = command.name == "transpose"
            guard after != before ? addedStep || after.text == before.text : !addedStep || mayRepeatText else {
                return fail(addedStep ? "nothing changed but there is an undo step" : "there is no undo step")
            }
            guard addedStep else { continue }
            history.append(before)
            textView.undoManager?.undo()
            guard state() == before else {
                return fail("after undo \(state()), expected \(before)")
            }
            textView.undoManager?.redo()
            guard state() == after else {
                return fail("after redo \(state()), expected \(after)")
            }
        }
        log.append("undo everything")
        while let expected = history.popLast() {
            textView.undoManager?.undo()
            guard state() == expected else {
                return fail("undoing everything: \(state()), expected \(expected)")
            }
        }
        guard textView.undoManager?.canUndo == false else {
            return fail("there are more undo steps than commands that changed something")
        }
        return true
    }

    private static func problem(in state: State, view: TextView) -> String? {
        let lines = EditingFuzzTests.lineCount(of: state.text)
        guard view.lineHandleStatistics.lineCount == lines else {
            return "line count \(view.lineHandleStatistics.lineCount), expected \(lines) in \(state.text.debugDescription)"
        }
        let boundaries = Set(EditingFuzzTests.graphemeBoundaries(of: state.text))
        guard !state.selections.ranges.isEmpty,
              state.selections.ranges.allSatisfy({ boundaries.contains($0.location) && boundaries.contains($0.upperBound) }) else {
            return "invalid selections \(state.selections.ranges) in \(state.text.debugDescription)"
        }
        return nil
    }
}
