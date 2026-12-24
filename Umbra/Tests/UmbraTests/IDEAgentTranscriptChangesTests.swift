import AgentKit
import Foundation
import Testing

@testable import Umbra

/// What the views beside a streaming transcript read instead of its entries (`IDEAgentTranscriptChanges`), and
/// the parsed arguments the rows share with it (`IDEAgentEditedPaths`).
@Suite struct IDEAgentTranscriptChangesTests {
    private func call(_ name: String, _ arguments: String, output: String? = "ok") -> IDEAgentEntry {
        var entry = IDEAgentEntry(kind: .toolCall(name: name), text: arguments)
        entry.callID = entry.id.uuidString
        entry.output = output.map { ToolOutput($0) }
        return entry
    }

    private func card(_ paths: [String]) -> IDEAgentEntry {
        var entry = IDEAgentEntry(kind: .changes, text: "")
        entry.fileChanges = paths.map { IDEAgentFileChange(path: $0, original: nil) }
        return entry
    }

    private func text(_ kind: IDEAgentEntry.Kind, _ text: String = "text") -> IDEAgentEntry {
        IDEAgentEntry(kind: kind, text: text)
    }

    @Test func streamingTextLeavesTheSummaryEqual() {
        let known = IDEAgentEditedPaths()
        var entries = [
            text(.user), call("write_file", #"{"path":"A.swift","content":"x"}"#), card(["A.swift"]),
            text(.user), text(.assistant, "First line.\nSecond line.\nThird line.\n")
        ]
        let before = IDEAgentTranscriptChanges.make(entries, paths: known)
        for index in 0..<50 { entries[4].text += "More text \(index).\n" }
        #expect(IDEAgentTranscriptChanges.make(entries, paths: known) == before)
        #expect(before.replyExcerpt == "First line. Second line. Third line.")

        entries.append(card(["B.swift"]))
        let after = IDEAgentTranscriptChanges.make(entries, paths: known)
        #expect(after != before)
        #expect(after.cards.count == 2)
        #expect(after.turnCardCount == 1, "the first card belongs to the earlier turn")
        entries[5].isReverted = true
        #expect(IDEAgentTranscriptChanges.make(entries, paths: known) != after, "a revert is noticed")
    }

    @Test func filesOfTheTurnAreListedUntilACardListsThem() {
        let known = IDEAgentEditedPaths()
        var entries = [
            call("write_file", #"{"path":"Old.swift"}"#), text(.user),
            call("write_file", #"{"path":"A.swift"}"#), call("edit_file", #"{"path":"A.swift"}"#),
            call("edit_file", #"{"path":"B.swift"}"#), call("write_file", #"{"path":"Unfinished.swift"}"#, output: nil)
        ]
        #expect(IDEAgentTranscriptChanges.make(entries, paths: known).turnEditedPaths == ["A.swift", "B.swift"])
        entries.append(card(["A.swift"]))
        #expect(IDEAgentTranscriptChanges.make(entries, paths: known).turnEditedPaths == ["B.swift"])
    }

    @Test func argumentsAreParsedOnceAndAgainOnlyWhenTheyChange() {
        let known = IDEAgentEditedPaths()
        var entries = [text(.user)]
        for index in 0..<20 { entries.append(call("write_file", #"{"path":"File\#(index).swift","content":"x"}"#)) }
        entries.append(call("run_command", #"{"command":"ls"}"#))
        entries.append(text(.assistant))
        let fresh = IDEAgentTranscriptRows.make(entries, isRunning: true)
        for _ in 0..<30 {
            entries[22].text += " and more"
            _ = IDEAgentTranscriptChanges.make(entries, paths: known)
            _ = IDEAgentTranscriptRows.make(entries, isRunning: true, paths: known)
        }
        #expect(known.parseCount == 20)
        #expect(IDEAgentTranscriptRows.make(entries, isRunning: true, paths: known).first { $0.id == entries[1].id }
            == fresh.first { $0.id == entries[1].id })

        entries[1].text = #"{"path":"Renamed.swift"}"#
        #expect(known.paths(of: entries[1]) == ["Renamed.swift"])
        #expect(known.parseCount == 21)

        known.trim(toEntryCount: 5)
        _ = known.paths(of: entries[2])
        #expect(known.parseCount == 22, "a chat with fewer entries starts over")
    }

    @Test(arguments: [
        ("", ""), ("\n\n", ""), ("one", "one"), ("\none\n\ntwo\nthree\nfour", "one two three"),
        (String(repeating: "a", count: 200), String(repeating: "a", count: 200)),
        (String(repeating: "a", count: 5_000) + "\nb", String(repeating: "a", count: 199) + "…")
    ])
    func theExcerptIsTheFirstLinesCutShort(reply: String, expected: String) {
        let excerpt = IDEAgentTabPreview.excerpt(of: reply)
        #expect(excerpt == expected)
        #expect(IDEAgentTabPreview.excerpt(of: excerpt) == expected)
    }

    @Test func theMinimapNamesATurnByItsFirstLineWithText() {
        let items = IDEAgentMinimapItems.make([text(.user, "\n\nQuestion\nmore"), text(.assistant, "Answer\n\nrest\nof it")])
        #expect(items.map(\.prompt) == ["Question"])
        #expect(items.map(\.reply) == ["Answer"])
    }
}
