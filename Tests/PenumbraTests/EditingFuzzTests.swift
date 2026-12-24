import AppKit
import XCTest
@testable import Penumbra
@_spi(Benchmarks) import Penumbra

/// Seeded random edit / selection / undo / redo sequences, run on a real `TextView` and on a plain
/// `String` model that shares no code with the editor. After every step the view must agree with the
/// model on text, line count, and the validity of the selection.
///
/// A failure message carries the seed and the operation log; to reproduce, add the seed to
/// `regressionSeeds` (they always run) or run `testSingleSeed` with `FUZZ_SEED=<n>`.
/// The alphabet is deliberately hostile: combining marks, ZWJ emoji, surrogate pairs, CJK, RTL, CRLF.
@MainActor
final class EditingFuzzTests: XCTestCase {
    /// Seeds that once failed, kept forever.
    private static let regressionSeeds: [UInt64] = [139]
    private static let defaultSeedCount = 40
    private static let stepsPerSeed = 80

    private static let alphabet: [String] = [
        "a", "b", "c", " ", "\n", "\r\n", "\t", "é", "e\u{301}", "😀", "👨‍👩‍👧", "🇯🇵", "中", "文", "א", "ב", "{", "}", "\"",
    ]

    func testSeededSequencesAgreeWithTheReferenceModel() {
        let count = Int(ProcessInfo.processInfo.environment["FUZZ_SEEDS"] ?? "") ?? Self.defaultSeedCount
        for seed in Self.regressionSeeds + (1 ... UInt64(count)).map({ $0 }) {
            if !run(seed: seed) { return } // one failing seed is enough; the log names it
        }
    }

    func testSingleSeed() throws {
        guard let value = ProcessInfo.processInfo.environment["FUZZ_SEED"], let seed = UInt64(value) else {
            throw XCTSkip("set FUZZ_SEED to replay one seed")
        }
        XCTAssertTrue(run(seed: seed))
    }

    // MARK: - Driver

    private struct Snapshot {
        var text: String
        var selections: [NSRange]
        /// Index into `selections`.
        var primary = 0
        /// Parallel to `selections`; empty means none is reversed.
        var reversed: [Bool] = []
    }

    @discardableResult
    private func run(seed: UInt64) -> Bool {
        var random = FuzzRandom(seed: seed)
        var model = Snapshot(text: "", selections: [NSRange(location: 0, length: 0)])
        var undoStack: [Snapshot] = []
        var redoStack: [Snapshot] = []
        var log: [String] = []

        let textView = makeFocusedTextView(text: "")
        textView.undoManager?.removeAllActions()
        let input = textView.window!.firstResponder as! TextInputView
        // Each seed builds a window and a view; close it so a long run does not pile them up.
        defer {
            // A code-created NSWindow releases itself on close by default; ARC would release it a second time.
            textView.window?.isReleasedWhenClosed = false
            textView.window?.close()
        }

        func fail(_ message: String, step: Int) -> Bool {
            XCTFail("seed \(seed) step \(step): \(message)\nops: \(log.suffix(12).joined(separator: " | "))")
            return false
        }

        for step in 0 ..< Self.stepsPerSeed {
            let boundaries = Self.graphemeBoundaries(of: model.text)
            let ns = model.text as NSString
            func randomBoundary() -> Int { boundaries[Int(random.next() % UInt64(boundaries.count))] }
            func randomRange() -> NSRange {
                let a = randomBoundary(), b = randomBoundary()
                return NSRange(location: min(a, b), length: abs(a - b))
            }
            func randomText() -> String {
                (0 ..< 1 + Int(random.next() % 4)).map { _ in Self.alphabet[Int(random.next() % UInt64(Self.alphabet.count))] }.joined()
            }
            /// 1-4 disjoint ranges, in document order, separated by at least one grapheme.
            func randomSelections() -> [NSRange] {
                let wanted = 1 + Int(random.next() % 4)
                var picked: [NSRange] = []
                for _ in 0 ..< wanted * 3 where picked.count < wanted {
                    let candidate = randomRange()
                    // Two non-empty selections may touch; a caret may not touch anything, or it would merge.
                    if picked.allSatisfy({ other in
                        candidate.upperBound < other.location || candidate.location > other.upperBound
                            || (candidate.length > 0 && other.length > 0
                                && (candidate.upperBound == other.location || candidate.location == other.upperBound))
                    }) {
                        picked.append(candidate)
                    }
                }
                return picked.sorted { $0.location < $1.location }
            }
            /// Applies `replacement(range)` at every selection of the model, bottom-up, and returns the new text
            /// and the carets placed after each replacement.
            func applyAtEverySelection(_ replacement: (NSRange) -> (range: NSRange, text: String)) -> Snapshot {
                var text = model.text as NSString
                var shift = 0
                var carets: [NSRange] = []
                for selection in model.selections { // document order: track the running offset
                    let (range, inserted) = replacement(selection)
                    let adjusted = NSRange(location: range.location + shift, length: range.length)
                    let insertedLength = (inserted as NSString).length
                    text = text.replacingCharacters(in: adjusted, with: inserted) as NSString
                    carets.append(NSRange(location: adjusted.location + insertedLength, length: 0))
                    shift += insertedLength - range.length
                }
                // Carets that land on the same position are one caret (`MultiSelectionController` normalization).
                var distinct: [NSRange] = []
                var primary = 0
                for (index, caret) in carets.enumerated() {
                    if distinct.last != caret { distinct.append(caret) }
                    if index == model.primary { primary = distinct.count - 1 }
                }
                return Snapshot(text: text as String, selections: distinct, primary: primary)
            }

            switch random.next() % 12 {
            case 0 ..< 3: // type at every caret / over every selection (no line breaks: those auto-indent)
                let text = randomText().replacingOccurrences(of: "\r\n", with: "x").replacingOccurrences(of: "\n", with: "y")
                log.append("type \(text.debugDescription) over \(model.selections)")
                undoStack.append(model); redoStack.removeAll()
                model = applyAtEverySelection { ($0, text) }
                textView.insertText(text)
                textView.undoManager?.endUndoGrouping()
            case 3 ..< 5: // replace an arbitrary range (any text, including line breaks), then collapse to one caret
                let range = randomRange(), text = randomText()
                log.append("replace \(range) with \(text.debugDescription)")
                undoStack.append(model); redoStack.removeAll()
                // Inserted text is normalized to the document's line ending (LF here): `TextInputView.swift:4017`.
                let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
                model.text = ns.replacingCharacters(in: range, with: normalized)
                textView.replace(range, withText: text)
                textView.undoManager?.endUndoGrouping()
                // Where a programmatic replace leaves the selections is not specified, so the model does not
                // predict it: pin one caret, and let the invariants check that whatever the view did is valid.
                model = Snapshot(text: model.text, selections: [NSRange(location: range.location + (normalized as NSString).length, length: 0)])
                textView.selectedRanges = model.selections
            case 5 ..< 7: // move the caret(s) / select
                let selections = randomSelections()
                let primary = Int(random.next() % UInt64(selections.count))
                let reversed = selections.map { $0.length > 0 && random.next() % 2 == 0 }
                log.append("select \(selections) primary \(primary) reversed \(reversed)")
                model = Snapshot(text: model.text, selections: selections, primary: primary, reversed: reversed)
                input.applySelectedRanges(selections, reversed: reversed, primaryIndex: primary)
            case 7: // delete: selections are removed, an empty caret removes the grapheme before it
                log.append("delete at \(model.selections)")
                let previous = model
                let before = boundaries
                let edited = applyAtEverySelection { selection in
                    if selection.length > 0 { return (selection, "") }
                    guard selection.location > 0, let index = before.firstIndex(of: selection.location), index > 0 else {
                        return (selection, "")
                    }
                    return (NSRange(location: before[index - 1], length: selection.location - before[index - 1]), "")
                }
                model = edited
                textView.deleteBackward()
                textView.undoManager?.endUndoGrouping()
                // A delete that removed nothing (caret at the start) registers no undo step.
                if edited.text != previous.text {
                    undoStack.append(previous)
                    redoStack.removeAll()
                }
            case 8:
                guard let previous = undoStack.popLast() else { continue }
                log.append("undo")
                redoStack.append(model)
                model = previous
                textView.undoManager?.undo()
            case 9:
                guard let next = redoStack.popLast() else { continue }
                log.append("redo")
                undoStack.append(model)
                model = next
                textView.undoManager?.redo()
            default:
                continue
            }

            // Invariants.
            guard textView.text == model.text else {
                return fail("text differs: view \(textView.text.debugDescription) model \(model.text.debugDescription)", step: step)
            }
            let expectedLines = Self.lineCount(of: model.text)
            guard textView.lineHandleStatistics.lineCount == expectedLines else {
                return fail("line count \(textView.lineHandleStatistics.lineCount), expected \(expectedLines) in \(model.text.debugDescription)", step: step)
            }
            let length = (model.text as NSString).length
            let validBoundaries = Set(Self.graphemeBoundaries(of: model.text))
            let viewSelections = textView.selectedRanges.sorted { $0.location < $1.location }
            for range in viewSelections {
                guard range.location >= 0, range.upperBound <= length,
                      validBoundaries.contains(range.location), validBoundaries.contains(range.upperBound) else {
                    return fail("selection \(range) is out of bounds or inside a grapheme cluster of \(model.text.debugDescription)", step: step)
                }
            }
            let current = input.multiSelectionController.current
            let expectedReversed = model.reversed.isEmpty ? model.selections.map { _ in false } : model.reversed
            guard current.primaryIndex == model.primary, current.reversed == expectedReversed else {
                return fail("primary \(current.primaryIndex) reversed \(current.reversed), model \(model.primary) \(expectedReversed), at \(viewSelections)", step: step)
            }
            guard viewSelections == model.selections else {
                return fail("selections differ: view \(viewSelections) model \(model.selections) in \(model.text.debugDescription)", step: step)
            }
        }
        return true
    }

    // MARK: - Reference model helpers (independent of the editor)

    /// UTF-16 offsets of every extended grapheme cluster boundary, including 0 and the end.
    static func graphemeBoundaries(of text: String) -> [Int] {
        var offsets = [0]
        var position = 0
        for character in text {
            position += character.utf16.count
            offsets.append(position)
        }
        return offsets
    }

    /// The number of lines: one more than the line breaks, where CRLF is one break and a lone CR or LF is one.
    static func lineCount(of text: String) -> Int {
        var count = 1
        let units = Array(text.utf16)
        var index = 0
        while index < units.count {
            if units[index] == 0x0D {
                count += 1
                if index + 1 < units.count, units[index + 1] == 0x0A { index += 1 }
            } else if units[index] == 0x0A {
                count += 1
            }
            index += 1
        }
        return count
    }
}

/// Small deterministic generator, so a seed always means the same sequence.
struct FuzzRandom: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
