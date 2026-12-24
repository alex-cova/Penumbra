@preconcurrency import AppKit
import XCTest
@testable import Penumbra

/// What a deletion removes when there is a selection, when there are several carets, and next to pairs.
@MainActor
final class DeletionScenarioTests: XCTestCase {
    private func press(_ keyCode: UInt16, _ flags: NSEvent.ModifierFlags = []) -> (TextView) -> Void {
        { self.send(self.keyEvent(keyCode: keyCode, flags: flags), to: $0) }
    }

    private func deleteWordBackward(_ textView: TextView) { press(TestKeyCode.delete, .option)(textView) }
    private func deleteWordForward(_ textView: TextView) { press(TestKeyCode.forwardDelete, .option)(textView) }

    // MARK: - Delete word

    func testDeleteWordWorksAtEveryCaret() {
        assertScenario("one two|\nthree four|\nfive|", "one |\nthree |\n|") { self.deleteWordBackward($0) }
        assertScenario("|one two\n|three four", "| two\n| four") { self.deleteWordForward($0) }
    }

    func testDeleteWordWithASelectionDeletesOnlyTheSelection() {
        assertScenario("one two «three» four", "one two | four") { self.deleteWordBackward($0) }
        assertScenario("one two «three» four", "one two | four") { self.deleteWordForward($0) }
        assertScenario("one «two» x three|", "one | x |") { self.deleteWordBackward($0) }
    }

    func testCaretsInOneWordDeleteItOnce() {
        assertScenario("ab cd|ef|", "ab |") { self.deleteWordBackward($0) }
        assertScenario("|ab|cd ef", "| ef") { self.deleteWordForward($0) }
    }

    func testDeleteWordAtTheEdgesOfTheDocumentChangesNothing() {
        assertScenario("|one", "|one") { self.deleteWordBackward($0) }
        assertScenario("one|", "one|") { self.deleteWordForward($0) }
        assertScenario("|one two|", "|one |") { self.deleteWordBackward($0) }
    }

    // MARK: - An explicit selection is deleted as it is

    func testBackspaceOnASelectedOpenerLeavesItsCloser() {
        let pairs: (TextView) -> Void = {
            $0.characterPairs = [BasicCharacterPair(leading: "(", trailing: ")", kind: .bracket)]
            $0.characterPairTrailingComponentDeletionMode = .immediatelyFollowingLeadingComponent
        }
        assertScenario("f«(»)", "f|)", configure: pairs) { $0.deleteBackward() }
        assertScenario("f(|)", "f|", configure: pairs) { $0.deleteBackward() }
    }

    func testBackspaceOnOneSelectedIndentCharacterDeletesOnlyThatOne() {
        assertScenario("   « »x", "   |x", configure: { $0.indentStrategy = .space(length: 4) }) { $0.deleteBackward() }
    }

    // MARK: - Pairs at several carets

    func testBackspaceBetweenPairsAtEveryCaretDeletesBothHalves() {
        assertScenario("a(|)\nb(|)\nc|", "a|\nb|\n|", configure: {
            $0.characterPairs = [BasicCharacterPair(leading: "(", trailing: ")", kind: .bracket)]
            $0.characterPairTrailingComponentDeletionMode = .immediatelyFollowingLeadingComponent
        }) { $0.deleteBackward() }
    }

    func testAnInnerPairAtSeveralCaretsIsDeletedOnce() {
        assertScenario("(|(|))", "|)", configure: {
            $0.characterPairs = [BasicCharacterPair(leading: "(", trailing: ")", kind: .bracket)]
            $0.characterPairTrailingComponentDeletionMode = .immediatelyFollowingLeadingComponent
        }) { $0.deleteBackward() }
    }
}
