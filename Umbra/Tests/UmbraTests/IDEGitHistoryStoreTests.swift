import Foundation
import GitIntelligence
import XCTest
@testable import Umbra

/// The workspace's history list over real scratch repositories.
@MainActor
final class IDEGitHistoryStoreTests: XCTestCase, @unchecked Sendable {
    private var directory: URL!
    private let runner = SystemGitRunner()

    override func setUp() async throws {
        let directory = try await MainActor.run { () -> URL in
            try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: SystemGitRunner.executablePath), "git is not installed")
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("git-history-\(UUID().uuidString)", isDirectory: true)
                .resolvingSymlinksInPath()
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            self.directory = url
            return url
        }
        for args in [["init", "-q", "-b", "main"], ["config", "user.name", "Tester"],
                     ["config", "user.email", "t@example.com"], ["config", "commit.gpgsign", "false"]] {
            _ = try await runner.run(args, in: directory)
        }
    }

    override func tearDown() async throws {
        await MainActor.run { if let directory { try? FileManager.default.removeItem(at: directory) } }
    }

    /// A linear history of `count` commits on `main`, with "needle" in the message of the ones in `needles`
    /// (1-based), built with `fast-import` so a thousand commits take no time.
    static func buildHistory(
        _ count: Int, in directory: URL, needles: Set<Int> = [], author: @escaping (Int) -> String = { _ in "Tester" }
    ) async throws {
        var stream = ""
        for number in 1...count {
            let name = author(number)
            let subject = needles.contains(number) ? "needle \(number)" : "commit \(number)"
            stream += "commit refs/heads/main\nmark :\(number)\n"
            stream += "committer \(name) <\(name.lowercased())@example.com> \(1_600_000_000 + number * 60) +0000\n"
            stream += "data \(subject.utf8.count)\n\(subject)\n"
            if number > 1 { stream += "from :\(number - 1)\n" }
            stream += "M 100644 inline f.txt\ndata \(String(number).utf8.count)\n\(number)\n\n"
        }
        let streamURL = directory.appendingPathComponent("stream.fi")
        try Data(stream.utf8).write(to: streamURL)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: SystemGitRunner.executablePath)
        process.arguments = ["fast-import", "--quiet", "--date-format=raw"]
        process.currentDirectoryURL = directory
        process.standardInput = try FileHandle(forReadingFrom: streamURL)
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        try FileManager.default.removeItem(at: streamURL)
        _ = try await SystemGitRunner().run(["reset", "-q", "--hard", "main"], in: directory)
    }

    private func makeHistory(_ count: Int, needles: Set<Int> = [], author: @escaping (Int) -> String = { _ in "Tester" }) async throws {
        try await Self.buildHistory(count, in: directory, needles: needles, author: author)
    }

    private func makeStore() -> IDEGitHistoryStore {
        let root = directory!
        return IDEGitHistoryStore(repository: { await GitRepository.discover(from: root) })
    }

    private func waitUntil(_ description: String, timeout: TimeInterval = 20, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("Timed out waiting for \(description)") }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private func loaded(_ store: IDEGitHistoryStore) async throws {
        store.reload()
        try await waitUntil("the first page") { !store.isLoading && store.revision > 0 }
    }

    // MARK: - Paging

    func testTheFirstPageIs300CommitsAndTheNextAsksForThreeTimesAsMany() async throws {
        try await makeHistory(1_300)
        let store = makeStore()
        try await loaded(store)
        XCTAssertEqual(store.rows.count, 300)
        XCTAssertFalse(store.isComplete)
        XCTAssertEqual(store.rows.first?.commit?.subject, "commit 1300")

        store.loadMore()
        try await waitUntil("the second page") { !store.isLoading && store.rows.count > 300 }
        XCTAssertEqual(store.rows.count, 1_200, "300 loaded, 900 more asked for")
        XCTAssertFalse(store.isComplete)

        store.loadMore()
        try await waitUntil("the last page") { !store.isLoading && store.rows.count == 1_300 }
        XCTAssertTrue(store.isComplete, "100 came back of the 3,600 asked for")
        store.loadMore()
        XCTAssertFalse(store.isLoading, "nothing more to ask for")
    }

    func testPagedRowsAreTheRowsOfOneLayoutPass() async throws {
        try await makeHistory(700)
        let store = makeStore()
        try await loaded(store)
        store.loadMore()
        try await waitUntil("everything") { store.isComplete && store.rows.count == 700 }

        let discovered = await GitRepository.discover(from: directory)
        let repo = try XCTUnwrap(discovered)
        let all = try await repo.log(scope: .all, limit: 1_000)
        var layout = GitGraphLayout(headHash: all.first?.hash)
        let expected = layout.append(all)
        XCTAssertEqual(store.rows.map(\.graph), expected)
        XCTAssertEqual(store.rows.map(\.id), all.map(\.hash))
    }

    func testTheHeadCommitIsFlaggedAndIndexed() async throws {
        try await makeHistory(5)
        let store = makeStore()
        try await loaded(store)
        XCTAssertEqual(store.rows.filter(\.graph.isHead).map(\.id), [store.headHash])
        let head = try XCTUnwrap(store.headHash)
        XCTAssertEqual(store.index(of: head), 0)
        XCTAssertNil(store.index(of: "nope"))
    }

    func testEnsureLoadedPagesUntilTheCommitIsThere() async throws {
        try await makeHistory(2_000)
        let store = makeStore()
        try await loaded(store)
        let discovered = await GitRepository.discover(from: directory)
        let repo = try XCTUnwrap(discovered)
        let oldest = try await repo.log(scope: .all, skip: 1_999, limit: 1).first!.hash
        XCTAssertNil(store.index(of: oldest))
        let found = await store.ensureLoaded(oldest)
        XCTAssertTrue(found)
        XCTAssertEqual(store.index(of: oldest), 1_999)
        XCTAssertTrue(store.isComplete)
    }

    func testAHashNoBranchHoldsIsNotChasedForever() async throws {
        try await makeHistory(50)
        let store = makeStore()
        try await loaded(store)
        let found = await store.ensureLoaded(String(repeating: "f", count: 40))
        XCTAssertFalse(found)
        XCTAssertTrue(store.isComplete, "it stopped because history ended")
    }

    // MARK: - Working tree

    func testTheWorkingTreeRowComesAndGoesWithTheChanges() async throws {
        try await makeHistory(20)
        let store = makeStore()
        try await loaded(store)
        XCTAssertFalse(store.rows[0].isWorkingTree)

        store.setWorkingTreeChanges(3)
        try await waitUntil("the working-tree row") { store.rows.first?.isWorkingTree == true }
        XCTAssertEqual(store.rows.count, 21)
        XCTAssertEqual(store.rows[0].changeCount, 3)
        XCTAssertEqual(store.rows[0].graph.nodeLane, 0)
        XCTAssertEqual(store.index(of: GitGraphLayout.workingTreeHash), 0)

        store.setWorkingTreeChanges(5)
        XCTAssertEqual(store.rows[0].changeCount, 5, "a different count only updates the row")
        XCTAssertEqual(store.rows.count, 21)

        store.setWorkingTreeChanges(0)
        try await waitUntil("the row to go") { store.rows.count == 20 }
        XCTAssertNil(store.index(of: GitGraphLayout.workingTreeHash))
    }

    func testChangesKnownBeforeTheFirstPageAreInIt() async throws {
        try await makeHistory(10)
        let store = makeStore()
        store.setWorkingTreeChanges(2)
        try await loaded(store)
        XCTAssertTrue(store.rows[0].isWorkingTree)
        XCTAssertEqual(store.rows.count, 11)
        // The line from the node reaches HEAD, the next row.
        XCTAssertTrue(store.rows[1].graph.isHead)
        XCTAssertEqual(store.rows[0].graph.nodeLane, store.rows[1].graph.nodeLane)
    }

    func testTheWorkingTreeRowSurvivesPagingAndSurvivesALaterFlip() async throws {
        try await makeHistory(700)
        let store = makeStore()
        store.setWorkingTreeChanges(1)
        try await loaded(store)
        store.loadMore()
        try await waitUntil("everything") { store.isComplete && store.rows.count == 701 }
        XCTAssertEqual(store.rows.filter(\.isWorkingTree).count, 1)

        store.setWorkingTreeChanges(0)
        try await waitUntil("the row to go") { store.rows.count == 700 }
        store.setWorkingTreeChanges(4)
        try await waitUntil("the row to return") { store.rows.count == 701 }
        XCTAssertEqual(store.rows[0].changeCount, 4)
    }

    // MARK: - Filtering

    func testASearchListsMatchingCommitsWithNoLinesBetweenThem() async throws {
        try await makeHistory(40, needles: [5, 17, 30])
        let store = makeStore()
        try await loaded(store)
        store.filter.search = "needle"
        try await waitUntil("the results") { !store.isLoading && store.rows.count == 3 }
        XCTAssertEqual(store.rows.compactMap(\.commit?.subject), ["needle 30", "needle 17", "needle 5"])
        XCTAssertTrue(store.rows.allSatisfy { $0.graph.segments.isEmpty }, "unrelated commits must not look joined")
        XCTAssertTrue(store.isComplete)
        XCTAssertFalse(store.isTruncated)

        store.filter.search = ""
        try await waitUntil("the whole history") { !store.isLoading && store.rows.count == 40 }
        XCTAssertFalse(store.rows[1].graph.segments.isEmpty)
    }

    func testAnAuthorFilterAndAHashSearch() async throws {
        try await makeHistory(30) { $0 % 10 == 0 ? "Grace" : "Ada" }
        let store = makeStore()
        try await loaded(store)

        store.filter.author = "Grace"
        try await waitUntil("Grace's commits") { !store.isLoading && store.rows.count == 3 }
        XCTAssertTrue(store.rows.allSatisfy { $0.commit?.author == "Grace" })

        store.filter.author = nil
        let target = try XCTUnwrap(store.rows.last?.commit?.hash ?? nil)
        store.filter.search = String(target.prefix(10))
        try await waitUntil("the hash match") { !store.isLoading && store.rows.map(\.id) == [target] }
    }

    func testTypingAnAuthorNameFindsTheirCommits() async throws {
        try await makeHistory(12) { $0 == 4 ? "Margaret" : "Ada" }
        let store = makeStore()
        try await loaded(store)
        store.filter.search = "Margaret"
        try await waitUntil("the author's commit") { !store.isLoading && store.rows.count == 1 }
        XCTAssertEqual(store.rows[0].commit?.subject, "commit 4")
    }

    func testFilteredResultsAreCappedAndSaySo() async throws {
        try await makeHistory(520, needles: Set(1...520))
        let store = makeStore()
        try await loaded(store)
        store.filter.search = "needle"
        try await waitUntil("capped results") { !store.isLoading && store.rows.count == IDEGitHistoryStore.filteredLimit }
        XCTAssertTrue(store.isTruncated)
    }

    func testTheLastRequestWinsWhenTheFilterChangesQuickly() async throws {
        try await makeHistory(30, needles: [3])
        let store = makeStore()
        try await loaded(store)
        store.filter.search = "needle"
        store.filter.search = ""
        try await waitUntil("the unfiltered list") { !store.isLoading && store.rows.count == 30 }
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(store.rows.count, 30, "the search that was typed over never lands")
    }

    func testAFolderThatIsNotARepositoryReportsIt() async throws {
        let empty = FileManager.default.temporaryDirectory.appendingPathComponent("not-git-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: empty) }
        let store = IDEGitHistoryStore(repository: { await GitRepository.discover(from: empty) })
        store.reload()
        try await waitUntil("the failure") { store.failure != nil }
        XCTAssertTrue(store.rows.isEmpty)
        XCTAssertFalse(store.isLoading)
    }
}
