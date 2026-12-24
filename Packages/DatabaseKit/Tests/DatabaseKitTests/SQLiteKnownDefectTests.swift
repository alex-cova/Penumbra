import Foundation
import Testing

@testable import DatabaseKit

/// Reproductions of defects that are still in the product. Each one fails today and must pass once its defect is
/// fixed; then it moves to `SQLiteSessionTests`. They are not part of a normal run:
///
///     UMBRA_KNOWN_DEFECTS=1 swift test --package-path Packages/DatabaseKit --filter SQLiteKnownDefectTests
///
/// The query counts to 20 million, so a statement nobody can stop still ends by itself after a few seconds.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["UMBRA_KNOWN_DEFECTS"] == "1"), .serialized)
struct SQLiteKnownDefectTests {
    private static let longQuery = """
    WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 20000000) SELECT count(*) FROM c
    """

    /// `execute` has no task cancellation handler, as the MySQL and MongoDB sessions do.
    @Test func cancellingTheTaskStopsTheStatement() async throws {
        let session = try await SQLiteSession.open(SQLiteOpenOptions(location: .memory))
        let store = ResultStore(columns: [])
        let statement = Task { try await session.execute(Self.longQuery, into: store) }
        try await waitForColumns(store)
        statement.cancel()
        // Either answer is fine: a summary that says it was cancelled, or a cancellation error.
        let summary = try? await statement.value
        #expect(summary?.wasCancelled ?? true, "the cancelled task's statement ran to its end")
        await session.close()
    }

    /// SQLite ignores an interrupt while no statement steps, and the session keeps no note of it.
    @Test func aCancelThatComesBeforeTheFirstStepStopsTheStatement() async throws {
        let session = try await SQLiteSession.open(SQLiteOpenOptions(location: .memory))
        let store = ResultStore(columns: [])
        let hold = StoreHold()
        async let held: Void = store.block(on: hold)
        await hold.waitUntilHeld()
        // The statement is prepared and waits for the store to take its columns.
        let statement = Task { try await session.execute(Self.longQuery, into: store) }
        try await waitUntilExecuting(session)
        session.cancelRunning()
        hold.release()
        await held
        let summary = try await statement.value
        #expect(summary.wasCancelled, "the cancel was lost and the statement ran to its end")
        await session.close()
    }

    /// Worse than a lost cancel: after the close nothing can reach the connection, so an endless query never ends.
    @Test func closingBeforeTheFirstStepStopsTheStatement() async throws {
        let session = try await SQLiteSession.open(SQLiteOpenOptions(location: .memory))
        let store = ResultStore(columns: [])
        let hold = StoreHold()
        async let held: Void = store.block(on: hold)
        await hold.waitUntilHeld()
        let statement = Task { try await session.execute(Self.longQuery, into: store) }
        try await waitUntilExecuting(session)
        await session.close()
        hold.release()
        await held
        let summary = try? await statement.value
        #expect(summary?.wasCancelled ?? true, "the statement ran to its end on a closed session")
    }

    /// The connection is closed before the interrupted step's error is read, so SQLite answers "bad parameter or
    /// other API misuse", and that is what closing a console during a query reports.
    @Test func closingDuringAStatementReportsACancelNotAMisuse() async throws {
        let session = try await SQLiteSession.open(SQLiteOpenOptions(location: .memory))
        let store = ResultStore(columns: [])
        let sql = "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c) SELECT x FROM c"
        let statement = Task { try await session.execute(sql, into: store) }
        try await waitForRows(store)
        await session.close()
        let summary = try await statement.value
        #expect(summary.wasCancelled)
    }

    /// `execute` refuses a second statement from the moment the first one started.
    private func waitUntilExecuting(_ session: SQLiteSession) async throws {
        let probe = ResultStore(columns: [])
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            do {
                // Blank, so the probe itself never runs and cannot get in the statement's way.
                _ = try await session.execute("", into: probe)
            } catch DatabaseError.executionFailed(let message) where message.contains("already running") {
                return
            } catch DatabaseError.executionFailed {}
            try await Task.sleep(for: .milliseconds(1))
        }
        Issue.record("the statement never started")
    }

    private func waitForRows(_ store: ResultStore) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while await store.rowCount == 0 {
            try #require(ContinuousClock.now < deadline, "the statement never returned a row")
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    private func waitForColumns(_ store: ResultStore) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while await store.columns.isEmpty {
            try #require(ContinuousClock.now < deadline, "the statement never started")
            try await Task.sleep(for: .milliseconds(1))
        }
    }
}

/// Keeps a `ResultStore` busy, so a statement that hands it something waits there.
private final class StoreHold: Sendable {
    private let entered = DispatchSemaphore(value: 0)
    private let released = DispatchSemaphore(value: 0)

    func holdHere() {
        entered.signal()
        _ = released.wait(timeout: .now() + 10)
    }

    func waitUntilHeld() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                self.entered.wait()
                continuation.resume()
            }
        }
    }

    func release() { released.signal() }
}

private extension ResultStore {
    func block(on hold: StoreHold) { hold.holdHere() }
}
