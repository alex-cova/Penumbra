import XCTest
@testable import Umbra

final class IDEGitCommitMessagePartsTests: XCTestCase {
    func testASubjectAloneHasNoBody() {
        let parts = IDEGitCommitMessageParts(message: "Fix the thing")
        XCTAssertEqual(parts, IDEGitCommitMessageParts(subject: "Fix the thing", body: ""))
        XCTAssertEqual(parts.message, "Fix the thing")
    }

    func testTheBlankLineBetweenSubjectAndBodyIsNotPartOfTheBody() {
        let parts = IDEGitCommitMessageParts(message: "Fix\n\nWhy it broke.\nHow it was fixed.")
        XCTAssertEqual(parts.subject, "Fix")
        XCTAssertEqual(parts.body, "Why it broke.\nHow it was fixed.")
        XCTAssertEqual(parts.message, "Fix\n\nWhy it broke.\nHow it was fixed.")
    }

    func testAMessageWithoutABlankLineStillSplitsAtTheFirstLine() {
        let parts = IDEGitCommitMessageParts(message: "Fix\nmore")
        XCTAssertEqual(parts, IDEGitCommitMessageParts(subject: "Fix", body: "more"))
        XCTAssertEqual(parts.message, "Fix\n\nmore")
    }

    func testTheSubjectFollowsTheUsualLengths() {
        XCTAssertEqual(IDEGitCommitMessageParts(subject: String(repeating: "a", count: 50)).subjectLength, .fine)
        XCTAssertEqual(IDEGitCommitMessageParts(subject: String(repeating: "a", count: 51)).subjectLength, .long)
        XCTAssertEqual(IDEGitCommitMessageParts(subject: String(repeating: "a", count: 73)).subjectLength, .tooLong)
    }

    func testTypingASubjectThroughTheFormKeepsAnExistingBody() {
        var parts = IDEGitCommitMessageParts(message: "Old\n\nbody")
        parts.subject = "New"
        XCTAssertEqual(parts.message, "New\n\nbody")
    }
}

final class IDEGitCommitDraftsTests: XCTestCase {
    private func store() -> (IDEGitCommitDrafts, UserDefaults) {
        let defaults = UserDefaults(suiteName: "drafts-\(UUID().uuidString)")!
        return (IDEGitCommitDrafts(defaults: defaults), defaults)
    }

    func testADraftComesBackForItsRepositoryOnly() {
        let (drafts, _) = store()
        drafts.save("WIP: login", for: "/a")
        XCTAssertEqual(drafts.draft(for: "/a"), "WIP: login")
        XCTAssertNil(drafts.draft(for: "/b"))
    }

    func testABlankMessageRemovesTheDraft() {
        let (drafts, defaults) = store()
        drafts.save("x", for: "/a")
        drafts.save("  \n", for: "/a")
        XCTAssertNil(drafts.draft(for: "/a"))
        XCTAssertNil(defaults.data(forKey: "umbra.git.commitDrafts"), "nothing is left behind")
    }

    func testTheLeastRecentlyEditedRepositoriesAreDroppedPastTheLimit() {
        let (drafts, _) = store()
        let start = Date(timeIntervalSince1970: 1_000)
        for index in 0 ..< IDEGitCommitDrafts.limit + 3 {
            drafts.save("m\(index)", for: "/r\(index)", now: start.addingTimeInterval(Double(index)))
        }
        XCTAssertNil(drafts.draft(for: "/r0"))
        XCTAssertNil(drafts.draft(for: "/r2"))
        XCTAssertNotNil(drafts.draft(for: "/r3"))
        XCTAssertNotNil(drafts.draft(for: "/r\(IDEGitCommitDrafts.limit + 2)"))
    }
}

@MainActor
final class IDEGitChangeDragTests: XCTestCase {
    private func change(_ path: String, staged: IDEGitFileStatus?, unstaged: IDEGitFileStatus?) -> IDEGitChange {
        IDEGitChange(path: path, relativePath: path, staged: staged, unstaged: unstaged)
    }

    func testDroppingOntoTheOtherSectionActsOnTheWholeDraggedSelection() {
        let drag = IDEGitChangeDrag()
        let changes = [
            change("/a", staged: nil, unstaged: .modified),
            change("/b", staged: nil, unstaged: .untracked),
            change("/c", staged: .modified, unstaged: nil),
        ]
        drag.begin(from: .unstaged, paths: ["/a", "/b"])
        XCTAssertEqual(drag.targets(dropped: ["/a"], onto: .staged, changes: changes), ["/a", "/b"])
    }

    func testDroppingBackOntoTheSourceSectionDoesNothing() {
        let drag = IDEGitChangeDrag()
        let changes = [change("/a", staged: .modified, unstaged: .modified)]
        drag.begin(from: .staged, paths: ["/a"])
        XCTAssertEqual(drag.targets(dropped: ["/a"], onto: .staged, changes: changes), [])
    }

    func testAHalfStagedFileMovesOnlyFromTheSideItIsDraggedFrom() {
        let drag = IDEGitChangeDrag()
        let changes = [change("/a", staged: .modified, unstaged: .modified)]
        drag.begin(from: .staged, paths: ["/a"])
        XCTAssertEqual(drag.targets(dropped: ["/a"], onto: .unstaged, changes: changes), ["/a"])
    }

    func testConflictsAreNeverMovedAndAnUnknownDragIsIgnored() {
        let drag = IDEGitChangeDrag()
        let changes = [change("/a", staged: .conflicted, unstaged: .conflicted)]
        drag.begin(from: .conflict, paths: ["/a"])
        XCTAssertEqual(drag.targets(dropped: ["/a"], onto: .staged, changes: changes), [])
        drag.end()
        XCTAssertEqual(drag.targets(dropped: ["/a"], onto: .staged, changes: changes), [])
    }

    func testAFileDroppedThatTheDragDidNotCarryIsActedOnAlone() {
        let drag = IDEGitChangeDrag()
        let changes = [change("/a", staged: nil, unstaged: .modified), change("/z", staged: nil, unstaged: .modified)]
        drag.begin(from: .unstaged, paths: ["/a"])
        XCTAssertEqual(drag.targets(dropped: ["/z"], onto: .staged, changes: changes), ["/z"])
    }
}

@MainActor
final class IDEGitCommitDraftModelTests: XCTestCase {
    func testAMessageTypedInOneProjectComesBackWhenItIsOpenedAgain() throws {
        let defaults = UserDefaults(suiteName: "draft-model-\(UUID().uuidString)")!
        let first = FileManager.default.temporaryDirectory.appendingPathComponent("draft-a-\(UUID().uuidString)")
        let second = FileManager.default.temporaryDirectory.appendingPathComponent("draft-b-\(UUID().uuidString)")
        for url in [first, second] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        defer { for url in [first, second] { try? FileManager.default.removeItem(at: url) } }

        let model = IDEGitStatusModel()
        model.commitDrafts = IDEGitCommitDrafts(defaults: defaults)
        model.setRoot(first)
        model.commitMessage = "WIP: half a thought"
        model.setRoot(second)
        XCTAssertEqual(model.commitMessage, "", "another project has its own message")
        model.commitMessage = "Other"
        model.setRoot(first)
        XCTAssertEqual(model.commitMessage, "WIP: half a thought")
        model.setRoot(second)
        XCTAssertEqual(model.commitMessage, "Other")
        model.setRoot(nil)
    }

    func testAnAmendedMessageIsNotKeptAsADraft() throws {
        let defaults = UserDefaults(suiteName: "draft-amend-\(UUID().uuidString)")!
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("draft-c-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = IDEGitStatusModel()
        model.commitDrafts = IDEGitCommitDrafts(defaults: defaults)
        model.setRoot(dir)
        model.commitOptions.amend = true
        model.commitMessage = "the last commit's message"
        model.flushDraft()
        XCTAssertNil(model.commitDrafts.draft(for: dir.standardizedFileURL.path))
        model.setRoot(nil)
    }
}
