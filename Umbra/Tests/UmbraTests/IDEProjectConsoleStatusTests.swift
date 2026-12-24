import JavaIntelligence
import Observation
import XCTest

@testable import Umbra

/// The chrome around a build console asks whether there is output and when the run started. It must not be
/// evaluated again for every line of a build (`IDEProjectConsoleStatus`).
@MainActor
final class IDEProjectConsoleStatusTests: XCTestCase {
    /// Counts how often a view that reads `read` would be evaluated again, one turn per `turn()`.
    @MainActor
    private final class Reader {
        private(set) var changes = 0
        private let isDirty = Flag()
        private let read: @MainActor () -> Void

        private final class Flag: @unchecked Sendable { var isSet = false }

        init(_ read: @escaping @MainActor () -> Void) {
            self.read = read
            track()
        }

        func turn() {
            guard isDirty.isSet else {
                return
            }
            changes += 1
            track()
        }

        private func track() {
            let flag = isDirty
            flag.isSet = false
            withObservationTracking(read) { flag.isSet = true }
        }
    }

    func testAStreamingBuildChangesTheStatusOnlyWhenItStartsPrintsAndEnds() {
        let store = JDKSelectionStore(storeURL: FileManager.default.temporaryDirectory.appendingPathComponent("jdk-\(UUID().uuidString).json"))
        let system = IDEGradleProjectSystem(jdk: IDEJDKSelection(store: store), status: IDEProjectStatus())
        let chrome = Reader { _ = (system.consoleStatus.hasOutput, system.consoleStatus.startedAt, system.consoleStatus.finishedAt) }
        let console = Reader { _ = system.console.lines.count }
        for index in 0..<200 {
            system.appendConsoleNote("line \(index)")
            chrome.turn()
            console.turn()
        }
        XCTAssertEqual(console.changes, 200, "the console view follows every line")
        XCTAssertEqual(chrome.changes, 1, "the chrome follows only the first one")
        XCTAssertTrue(system.consoleStatus.hasOutput)

        system.projectDidChange(root: nil)
        chrome.turn()
        XCTAssertFalse(system.consoleStatus.hasOutput, "an emptied console is noticed")
        XCTAssertEqual(chrome.changes, 2)
    }

    func testTheStatusRepeatsWhatTheLogSays() {
        var log = IDEProjectConsoleLog()
        let status = IDEProjectConsoleStatus(following: log)
        XCTAssertFalse(status.hasOutput)
        XCTAssertNil(status.startedAt)

        log.reset()
        log.appendNote("Project: /tmp")
        log.markFinished()
        status.follow(log)
        XCTAssertTrue(status.hasOutput)
        XCTAssertEqual(status.startedAt, log.startedAt)
        XCTAssertEqual(status.finishedAt, log.finishedAt)
        XCTAssertFalse(status.hasSessionLog)

        log.reset()
        status.follow(log)
        XCTAssertFalse(status.hasOutput)
        XCTAssertNil(status.finishedAt)
    }

    func testAppendingLinesTogetherLeavesTheSameLogAsOneByOne() {
        let lines = (0..<(IDEProjectConsoleLog.maxLines + 250)).map { IDEProjectOutputLine(stream: .stdout, text: "\($0)") }
        var together = IDEProjectConsoleLog()
        for start in stride(from: 0, to: lines.count, by: 40) {
            together.appendProcessLines(Array(lines[start..<min(start + 40, lines.count)]))
        }
        var single = IDEProjectConsoleLog()
        for line in lines { single.appendProcessLine(line) }
        XCTAssertEqual(together.lines.map(\.text), single.lines.map(\.text))
        XCTAssertEqual(together.droppedCount, 250)
        XCTAssertEqual(together.totalLineCount, single.totalLineCount)
    }

    func testLinesThatArriveTogetherAreDeliveredTogetherAndInOrder() {
        let mailbox = IDEProjectOutputMailbox()
        var deliveries = 0
        for line in 0..<100 where mailbox.add(GradleOutputLine(stream: .stdout, text: "\(line)")) { deliveries += 1 }
        XCTAssertEqual(deliveries, 1, "the lines behind the first one wait for its delivery")
        XCTAssertEqual(mailbox.takeAll().map(\.text), (0..<100).map(String.init))
        XCTAssertTrue(mailbox.takeAll().isEmpty)
        XCTAssertTrue(mailbox.add(GradleOutputLine(stream: .stderr, text: "next")), "a line after a delivery asks for another")
    }

    func testNoLineIsLostWhileAReaderAndTheMainActorShareTheMailbox() async {
        let mailbox = IDEProjectOutputMailbox()
        var log = IDEProjectConsoleLog()
        let (deliveries, delivery) = AsyncStream.makeStream(of: Void.self)
        let reader = Task.detached {
            for line in 0..<2_000 where mailbox.add(GradleOutputLine(stream: .stdout, text: "\(line)")) { delivery.yield() }
            delivery.finish()
        }
        for await _ in deliveries { log.appendProcessLines(mailbox.takeAll()) }
        await reader.value
        XCTAssertEqual(log.lines.map(\.text), (0..<2_000).map(String.init))
    }
}
