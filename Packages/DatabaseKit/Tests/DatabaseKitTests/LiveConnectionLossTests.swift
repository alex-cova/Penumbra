import Foundation
import Testing

@testable import DatabaseKit

private let environment = ProcessInfo.processInfo.environment
private let liveEnabled = environment["UMBRA_DB_INTEGRATION"] == "1" && environment["GITHUB_ACTIONS"] != "true"

/// The server ends the connection (a restart, an idle timeout, an administrator, a laptop that
/// slept): what is running must end, what comes next must be told, and nothing may wait forever.
@Suite(.enabled(if: liveEnabled, "needs UMBRA_DB_INTEGRATION=1 and Scripts/db-test-env.sh up"), .serialized)
struct LiveConnectionLossTests {
    enum Server: String, CaseIterable, CustomTestStringConvertible {
        case postgres = "UMBRA_TEST_PG_URL"
        case mysql = "UMBRA_TEST_MYSQL_URL"

        var testDescription: String { self == .postgres ? "PostgreSQL" : "MySQL" }
        var ownID: String { self == .postgres ? "SELECT pg_backend_pid()" : "SELECT CONNECTION_ID()" }
        var sleep: String { self == .postgres ? "SELECT pg_sleep(30)" : "SELECT SLEEP(30)" }
        func kill(_ id: String) -> String {
            self == .postgres ? "SELECT pg_terminate_backend(\(id))" : "KILL \(id)"
        }
    }

    private struct TimedOut: Error {}

    private func connect(_ server: Server) async throws -> SQLSession {
        let url = try #require(environment[server.rawValue])
        return try await SQLSession.connect(login: SQLURLs.parse(url), readOnly: false)
    }

    /// Fails, instead of hanging the suite, when `body` does not end in time.
    private func within<T: Sendable>(
        _ limit: Duration = .seconds(5), _ body: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let (results, continuation) = AsyncThrowingStream<T, any Error>.makeStream()
        let work = Task {
            do { continuation.yield(try await body()); continuation.finish() } catch { continuation.finish(throwing: error) }
        }
        let timer = Task { try await Task.sleep(for: limit); continuation.finish(throwing: TimedOut()) }
        defer { timer.cancel(); work.cancel() }
        for try await value in results { return value }
        throw TimedOut()
    }

    /// The error `body` ends with; nil when it succeeds.
    private func failure<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) async -> (any Error)? {
        do { _ = try await within(.seconds(5), body); return nil } catch { return error }
    }

    private func kill(_ session: SQLSession, _ server: Server) async throws {
        let id = try #require(try await session.query(server.ownID).rows.first?[0])
        let other = try await connect(server)
        _ = try await other.query(server.kill(id))
        await other.disconnect()
        try await Task.sleep(for: .milliseconds(300))
    }

    @Test(arguments: Server.allCases)
    func theNextStatementSaysTheConnectionIsGone(_ server: Server) async throws {
        let session = try await connect(server)
        try await kill(session, server)
        for _ in 0..<2 {
            let error = await failure { try await session.query("SELECT 1") }
            #expect(error != nil && !(error is TimedOut), "got \(String(describing: error))")
        }
        #expect(await session.isConnectionLost)
        try await within { await session.disconnect() }
    }

    @Test(arguments: Server.allCases)
    func anOpenTransactionIsReportedAsLost(_ server: Server) async throws {
        let session = try await connect(server)
        try await session.beginTransaction()
        try await kill(session, server)
        #expect(await session.transactionState() == .lost, "the server has already rolled the work back")
        let commit = await failure { try await session.endTransaction(commit: true) }
        #expect(commit != nil && !(commit is TimedOut), "a commit that did not happen must not succeed")
        #expect(await session.transactionState() == .lost)
        try await within { await session.disconnect() }
    }

    @Test(arguments: Server.allCases)
    func aRunningStatementEndsWithTheConnection(_ server: Server) async throws {
        let session = try await connect(server)
        try await session.beginTransaction()
        let id = try #require(try await session.query(server.ownID).rows.first?[0])
        let running = Task { try await session.query(server.sleep) }
        try await Task.sleep(for: .milliseconds(400))
        let other = try await connect(server)
        _ = try await other.query(server.kill(id))
        let error = await failure { try await running.value }
        #expect(error != nil && !(error is TimedOut), "got \(String(describing: error))")
        #expect(await session.transactionState() == .lost)
        await other.disconnect()
        try await within { await session.disconnect() }
    }

    @Test(arguments: Server.allCases)
    func theSchemaIsReadAgainOnANewConnection(_ server: Server) async throws {
        let session = try await connect(server)
        _ = try await session.databaseNames()
        // The metadata connection is the only other one this session holds.
        let other = try await connect(server)
        let console = try #require(try await session.query(server.ownID).rows.first?[0])
        let own = try #require(try await other.query(server.ownID).rows.first?[0])
        let others = server == .postgres
            ? "SELECT pid FROM pg_stat_activity WHERE backend_type = 'client backend' AND pid NOT IN (\(console), \(own))"
            : "SELECT id FROM information_schema.processlist WHERE user <> 'system user' AND command = 'Sleep' AND id NOT IN (\(console), \(own))"
        for row in try await other.query(others).rows { _ = try? await other.query(server.kill(row[0] ?? "0")) }
        try await Task.sleep(for: .milliseconds(300))
        let names = try await within { try await session.databaseNames() }
        #expect(!names.isEmpty)
        #expect(await !session.isConnectionLost, "only the metadata connection went away")
        await other.disconnect()
        await session.disconnect()
    }

    /// A tunnel that drops, or a laptop that changes networks: the peer never answers and never
    /// closes. Cancel has to end the wait here, since the server cannot be asked.
    @Test(arguments: Server.allCases)
    func cancelEndsAStatementWhoseServerNoLongerAnswers(_ server: Server) async throws {
        let url = try #require(environment[server.rawValue])
        var login = try SQLURLs.parse(url)
        let relay = try FreezableRelay(to: login.port)
        defer { relay.stop() }
        login.port = relay.port
        let relayed = login
        let session = try await SQLSession.connect(login: relayed, readOnly: false)
        _ = try await session.query("SELECT 1")
        try await session.beginTransaction()
        relay.freeze()
        let running = Task { try await session.query("SELECT 1") }
        try await Task.sleep(for: .milliseconds(200))
        await session.setCancelDeliveryLimit(.milliseconds(500))
        try await within { await session.cancelRunning() }
        _ = await failure { try await running.value }
        #expect(await session.transactionState() == .lost)
        #expect(await session.isConnectionLost)
        try await within { await session.disconnect() }
    }

    @Test(arguments: Server.allCases)
    func aCancelledSubmitLeavesNoTransactionAndNoConflict(_ server: Server) async throws {
        let session = try await connect(server)
        _ = try await session.query("DROP TABLE IF EXISTS loss_probe")
        _ = try await session.query("CREATE TABLE loss_probe (id INT PRIMARY KEY, name VARCHAR(20))")
        _ = try await session.query("INSERT INTO loss_probe VALUES (1, 'one'), (2, 'two')")
        let blocker = try await connect(server)
        try await blocker.beginTransaction()
        _ = try await blocker.query("UPDATE loss_probe SET name = 'held' WHERE id = 2")

        let schema = server == .postgres ? "public" : "umbra"
        let type = server == .postgres ? "integer" : "int", text = server == .postgres ? "character varying" : "varchar"
        let id = SQLEditTarget.Column(resultIndex: 0, name: "id", typeName: type, isKey: true, isRequired: true, readOnlyReason: nil)
        let name = SQLEditTarget.Column(resultIndex: 1, name: "name", typeName: text, isKey: false, isRequired: false, readOnlyReason: nil)
        let target = SQLEditTarget(
            engine: session.engine, schema: schema, table: "loss_probe", keys: [id], columns: [id, name])
        let updates = [(1, "one"), (2, "two")].map { key, old in
            SQLiteOptimisticUpdate(
                keys: [.init(column: "id", value: .int(Int64(key)))],
                changes: [.init(column: "name", original: .text(old), replacement: .value(.text("new")))])
        }
        let submit = Task { try await session.applyUpdates(updates, target: target) }
        try await Task.sleep(for: .milliseconds(500))
        submit.cancel()
        let error = await failure { try await submit.value }
        #expect(error is CancellationError, "got \(String(describing: error))")
        #expect(await session.transactionState() == .none)
        try await blocker.endTransaction(commit: false)
        let rows = try await session.query("SELECT name FROM loss_probe ORDER BY id").rows
        #expect(rows == [["one"], ["two"]], "a cancelled submit keeps nothing")
        _ = try await session.query("DROP TABLE loss_probe")
        await blocker.disconnect()
        await session.disconnect()
    }

    @Test(arguments: Server.allCases)
    func aCommitCutShortIsNotReportedAsCancelledOrFailed(_ server: Server) async throws {
        for isTyped in [true, false] {
            var login = try SQLURLs.parse(try #require(environment[server.rawValue]))
            let relay = try FreezableRelay(to: login.port)
            defer { relay.stop() }
            login.port = relay.port
            let session = try await SQLSession.connect(login: login, readOnly: false)
            await session.setCancelDeliveryLimit(.milliseconds(300))
            try await session.beginTransaction()
            relay.freeze()
            let commit = Task {
                if isTyped { _ = try await session.query("COMMIT") } else { try await session.endTransaction(commit: true) }
            }
            try await Task.sleep(for: .milliseconds(100))
            await session.cancelRunning()
            let error = await failure { try await commit.value }
            #expect(error as? DatabaseError == .commitUnconfirmed, "got \(String(describing: error))")
            await session.disconnect()
        }
    }

    /// Two connections that wait for each other: the server ends one whole transaction, and what
    /// its owner runs next must not commit on its own.
    @Test func aMySQLDeadlockOnlyAllowsARollback() async throws {
        let first = try await connect(.mysql), second = try await connect(.mysql)
        _ = try await first.query("DROP TABLE IF EXISTS loss_probe_lock")
        _ = try await first.query("CREATE TABLE loss_probe_lock (id INT PRIMARY KEY, n INT) ENGINE=InnoDB")
        _ = try await first.query("INSERT INTO loss_probe_lock VALUES (1, 0), (2, 0)")
        try await first.beginTransaction()
        try await second.beginTransaction()
        _ = try await first.query("UPDATE loss_probe_lock SET n = 1 WHERE id = 1")
        _ = try await second.query("UPDATE loss_probe_lock SET n = 1 WHERE id = 2")
        let waiting = Task { try await first.query("UPDATE loss_probe_lock SET n = 1 WHERE id = 2") }
        try await Task.sleep(for: .milliseconds(200))
        let secondError = await failure { try await second.query("UPDATE loss_probe_lock SET n = 1 WHERE id = 1") }
        let firstError = await failure { try await waiting.value }
        #expect((firstError == nil) != (secondError == nil), "exactly one is the victim")
        let victim = firstError == nil ? second : first, other = firstError == nil ? first : second
        #expect(await victim.transactionState() == .aborted)
        await #expect(throws: DatabaseError.self) { try await victim.query("INSERT INTO loss_probe_lock VALUES (3, 0)") }
        await #expect(throws: DatabaseError.self) { try await victim.endTransaction(commit: true) }
        try await victim.endTransaction(commit: false)
        #expect(await victim.transactionState() == .none)
        try await other.endTransaction(commit: true)
        _ = try await first.query("DROP TABLE loss_probe_lock")
        await first.disconnect()
        await second.disconnect()
    }

    /// MySQL undoes the statement that failed and keeps the transaction (PostgreSQL does not).
    @Test func aFailedMySQLStatementKeepsTheTransaction() async throws {
        let session = try await connect(.mysql)
        _ = try await session.query("DROP TABLE IF EXISTS loss_probe_tx")
        _ = try await session.query("CREATE TABLE loss_probe_tx (id INT PRIMARY KEY)")
        try await session.beginTransaction()
        _ = try await session.query("INSERT INTO loss_probe_tx VALUES (1)")
        await #expect(throws: (any Error).self) { try await session.query("INSERT INTO loss_probe_tx VALUES (1)") }
        #expect(await session.transactionState() == .active(readOnly: false))
        try await session.endTransaction(commit: true)
        #expect(try await session.query("SELECT count(*) FROM loss_probe_tx").rows == [["1"]])
        _ = try await session.query("DROP TABLE loss_probe_tx")
        await session.disconnect()
    }
}

/// Forwards one local port to another until told to go silent: sockets stay open, bytes stop.
private final class FreezableRelay: @unchecked Sendable {  // every mutable member is behind `lock`
    let port: Int
    private let target: Int
    private let listener: Int32
    private let lock = NSLock()
    private var isFrozen = false
    private var sockets: [Int32] = []

    init(to target: Int) throws {
        self.target = target
        let listener = socket(AF_INET, 1 /* SOCK_STREAM */, 0)
        self.listener = listener
        var address = Self.loopback(0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                bind(listener, socketAddress, length) == 0 && listen(listener, 16) == 0
                    && getsockname(listener, socketAddress, &length) == 0
            }
        }
        guard listener >= 0, bound else { throw POSIXError(.EADDRNOTAVAIL) }
        port = Int(UInt16(bigEndian: address.sin_port))
        Thread.detachNewThread { [self] in
            while true {
                let client = accept(listener, nil, nil)
                guard client >= 0 else {
                    return
                }
                let server = socket(AF_INET, 1 /* SOCK_STREAM */, 0)
                var address = Self.loopback(self.target)
                _ = withUnsafePointer(to: &address) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                        connect(server, socketAddress, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                lock.withLock { sockets += [client, server] }
                Thread.detachNewThread { self.pump(from: client, to: server) }
                Thread.detachNewThread { self.pump(from: server, to: client) }
            }
        }
    }

    func freeze() { lock.withLock { isFrozen = true } }

    func stop() {
        shutdown(listener, 2 /* SHUT_RDWR */)
        for socket in lock.withLock({ sockets }) { shutdown(socket, 2 /* SHUT_RDWR */) }
    }

    private func pump(from source: Int32, to destination: Int32) {
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = read(source, &buffer, buffer.count)
            if lock.withLock({ isFrozen }) {
                if count <= 0 {
                    return
                }
                continue
            }
            guard count > 0, write(destination, buffer, count) == count else {
                shutdown(destination, 2 /* SHUT_RDWR */)
                return
            }
        }
    }

    private static func loopback(_ port: Int) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(port).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return address
    }
}
