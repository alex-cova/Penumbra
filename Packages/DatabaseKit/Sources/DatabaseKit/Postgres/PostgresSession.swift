import DatabaseCore
import Foundation
import Logging
import NIOConcurrencyHelpers
import NIOCore
import NIOSSL
import PostgresNIO

/// One PostgreSQL connection, owned by one actor.
///
/// Why one connection and no pool: a transaction, `SET search_path`, a temporary table or a
/// cursor belongs to a *connection*. With a pool, `BEGIN` and `COMMIT` typed in a console could
/// run on different connections (audit F-01). Here every statement of the session runs on the
/// same connection, in order, and a second statement is refused while one is running.
///
/// Cancellation uses a separate, lazily created connection that calls `pg_cancel_backend(pid)`,
/// so it is never queued behind the statement it is trying to stop. When the server cannot be
/// reached to cancel, the connection is dropped, which ends the wait and loses the transaction.
///
/// A connection that ends by itself (`isConnectionLost`) stays ended: an open transaction becomes
/// `.lost`, and every later call throws `connectionLost`. The owner makes a new session.
///
/// Read-only: when the session is read-only (or a call passes `forceReadOnly`), each statement
/// runs as `BEGIN READ ONLY; <statement>; ROLLBACK`. The server refuses writes inside it, including
/// writes hidden in a CTE or a function, so no scan of the SQL text is trusted for safety. The
/// extended query protocol also carries one statement per message, so a statement cannot smuggle
/// in a `COMMIT` to leave the read-only transaction and keep going.
public actor PostgresSession {
    public nonisolated let readOnly: Bool
    public nonisolated let login: SQLLogin
    public private(set) var serverInfo: ServerInfo
    public private(set) var capabilities: DatabaseCapabilities
    public private(set) var transaction: TransactionState = .none
    /// The backend process id, used to cancel from another connection.
    public nonisolated let backendPID: Int
    public let currentDatabase: String
    public let currentUser: String

    private let connection: PostgresConnection
    private let logger: Logger
    private var cancelConnection: PostgresConnection?
    private var runningStatement: UUID?
    private var runningWait: AbandonableWait?
    /// The statement has ended but a cancel for it is still on its way to the server. The next
    /// one waits, or it could be the one that is cancelled.
    private var isSettling = false
    private var isRunning: Bool { runningStatement != nil || isSettling }
    private var cancelDelivery: Task<Void, Never>?
    private var cancelRequested = false
    private var isClosed = false
    /// The connection ended without `close()`. Everything after that is refused.
    public private(set) var isConnectionLost = false
    /// How long a cancel may take to reach the server before the connection is given up.
    private var cancelDeliveryLimit: Duration = .seconds(5)

    func setCancelDeliveryLimit(_ limit: Duration) { cancelDeliveryLimit = limit }

    private init(
        connection: PostgresConnection, login: SQLLogin, readOnly: Bool, logger: Logger,
        backendPID: Int, serverInfo: ServerInfo, capabilities: DatabaseCapabilities,
        currentDatabase: String, currentUser: String
    ) {
        self.connection = connection
        self.login = login
        self.readOnly = readOnly
        self.logger = logger
        self.backendPID = backendPID
        self.serverInfo = serverInfo
        self.capabilities = capabilities
        self.currentDatabase = currentDatabase
        self.currentUser = currentUser
    }

    // MARK: - Connecting

    public static func connect(login: SQLLogin, readOnly: Bool) async throws -> PostgresSession {
        var logger = Logger(label: "com.umbra.editor.database.postgres")
        logger.logLevel = .warning
        let connection = try await openConnection(login: login, logger: logger)
        do {
            if let schema = login.postgresSchema {
                let quoted = try SQLIdentifiers.quote(schema, engine: .postgres)
                let access = try await connection.query(
                    "SELECT 1 FROM pg_catalog.pg_namespace WHERE nspname = \(schema) AND has_schema_privilege(oid, 'USAGE')",
                    logger: logger
                )
                var found = false
                for try await _ in access { found = true }
                guard found else { throw DatabaseError.executionFailed("Cannot use PostgreSQL schema \(schema).") }
                let changed = try await connection.query("SELECT pg_catalog.set_config('search_path', \(quoted), false)", logger: logger)
                for try await _ in changed {}
            }
            // Server facts, read once. These are the only queries that run on connect.
            let rows = try await connection.query(
                """
                SELECT pg_backend_pid(), current_setting('server_version_num')::int,
                       current_setting('server_version'), current_database(), current_user,
                       EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'postgis')
                """,
                logger: logger
            )
            var facts: [DatabaseValue] = []
            for try await row in rows {
                facts = row.map { PostgresValueDecoder.decode(
                    oid: $0.dataType.rawValue, isBinary: $0.format == .binary,
                    bytes: $0.bytes.map { Array($0.readableBytesView) }
                ) }
            }
            guard facts.count == 6, case .int(let pid) = facts[0], case .int(let versionNumber) = facts[1] else {
                throw DatabaseError.executionFailed("The server did not describe itself.")
            }
            var features: Set<String> = []
            if case .bool(true) = facts[5] { features.insert("postgis") }
            let info = ServerInfo(
                engine: .postgres, version: facts[2].rawText ?? "",
                majorVersion: Int(versionNumber) / 10_000, features: features
            )
            var capabilities: DatabaseCapabilities = [
                .transactions, .savepoints, .isolationLevels, .readOnlyTransactions, .cancellation,
                .explainText, .explainStructured, .explainAnalyze, .streamingCursor, .foreignKeys,
                .storedRoutines, .schemas, .notices,
            ]
            if features.contains("postgis") { capabilities.insert(.spatial) }
            if readOnly { capabilities.insert(.serverEnforcedReadOnly) }
            if readOnly {
                // Belt and braces: the per-statement `BEGIN READ ONLY` below is the guarantee;
                // this also covers anything that reaches the connection another way.
                try await connection.query("SET SESSION CHARACTERISTICS AS TRANSACTION READ ONLY", logger: logger)
            }
            let session = PostgresSession(
                connection: connection, login: login, readOnly: readOnly, logger: logger,
                backendPID: Int(pid), serverInfo: info, capabilities: capabilities,
                currentDatabase: facts[3].rawText ?? login.handshakeDatabase,
                currentUser: facts[4].rawText ?? login.username
            )
            connection.closeFuture.whenComplete { [weak session] _ in
                Task { await session?.connectionDidClose() }
            }
            return session
        } catch {
            try? await connection.close()
            throw Self.map(error)
        }
    }

    public static func test(login: SQLLogin) async throws {
        let session = try await connect(login: login, readOnly: true)
        await session.close()
    }

    private static func openConnection(login: SQLLogin, logger: Logger) async throws -> PostgresConnection {
        let password = login.password.isEmpty ? nil : login.password
        let configuration: PostgresConnection.Configuration
        if let socket = login.unixSocketPath {
            configuration = PostgresConnection.Configuration(
                unixSocketPath: socket, username: login.username, password: password,
                database: login.handshakeDatabase
            )
        } else {
            // `requireTLS` is TLS or nothing, with full certificate and host verification: a
            // server (or a man in the middle) that declines TLS is an error. `useTLS` alone is the
            // historical "prefer": TLS when offered, plain text otherwise (audit F-04).
            let tls: PostgresConnection.Configuration.TLS
            if login.useTLS || login.requireTLS {
                do {
                    let context = try NIOSSLContext(configuration: .makeClientConfiguration())
                    tls = login.requireTLS ? .require(context) : .prefer(context)
                } catch {
                    throw DatabaseError.executionFailed("Could not prepare TLS: \(error)")
                }
            } else {
                tls = .disable
            }
            configuration = PostgresConnection.Configuration(
                host: login.host, port: login.port, username: login.username, password: password,
                database: login.handshakeDatabase, tls: tls
            )
        }
        do {
            let options = configuration
            return try await AbandonableWait.run(limit: .seconds(60)) {
                try await PostgresConnection.connect(configuration: options, id: Self.nextConnectionID(), logger: logger)
            } discard: { late in
                try? await late.close()
            }
        } catch {
            throw map(error)
        }
    }

    private static let connectionCounter = ConnectionCounter()
    private static func nextConnectionID() -> Int { connectionCounter.next() }

    // MARK: - Running statements

    /// Runs one statement, delivering rows into `store`. Throws `DatabaseServerError` for a
    /// server-side error; the session stays usable (and `transaction` becomes `.aborted` if a
    /// transaction was open).
    public func execute(
        _ sql: String, parameters: [DatabaseValue] = [], into store: ResultStore, options: ExecuteOptions = ExecuteOptions()
    ) async throws -> ExecutionSummary {
        guard !isClosed else { throw DatabaseError.notConnected }
        guard !isGone else { markLost(); throw DatabaseError.connectionLost }
        guard !isRunning else {
            throw DatabaseError.executionFailed("A statement is already running on this connection.")
        }
        let trimmed = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw DatabaseError.executionFailed("Query is empty") }
        var bindings = PostgresBindings(capacity: parameters.count)
        for parameter in parameters {
            switch parameter {
            case .null: bindings.appendNull()
            case .text(let value): bindings.append(value)
            case .int(let value): bindings.append(value)
            case .double(let value): bindings.append(value)
            case .bool(let value): bindings.append(value)
            default: throw DatabaseError.executionFailed("Unsupported PostgreSQL parameter type.")
            }
        }
        let query = PostgresQuery(unsafeSQL: trimmed, binds: bindings)
        let start = ContinuousClock.now
        let statementID = UUID()
        let isWrapped = (readOnly || options.forceReadOnly) && !transaction.isOpen
        return try await withTaskCancellationHandler {
            do {
                return try await exclusively(statementID) {
                    try await self.execute(query, into: store, isWrapped: isWrapped, start: start)
                }
            } catch {
                if isConnectionLost, ["COMMIT", "END"].contains(SQLShaping.firstKeyword(in: trimmed) ?? "") {
                    throw DatabaseError.commitUnconfirmed
                }
                if cancelRequested || error is CancellationError {
                    // A cancelled statement is an outcome, not a failure.
                    var summary = ExecutionSummary()
                    summary.columns = await store.columns
                    summary.rowCount = await store.rowCount
                    summary.duration = ContinuousClock.now - start
                    summary.wasCancelled = true
                    return summary
                }
                throw Self.map(error)
            }
        } onCancel: {
            Task { await self.cancelRunning(markRequested: true, statementID: statementID) }
        }
    }

    private func execute(
        _ query: PostgresQuery, into store: ResultStore, isWrapped: Bool, start: ContinuousClock.Instant
    ) async throws -> ExecutionSummary {
        do {
            if isWrapped { try await connection.query("BEGIN READ ONLY", logger: logger) }
            var summary = try await run(query, into: store)
            summary.duration = ContinuousClock.now - start
            summary.wasCancelled = cancelRequested
            if isWrapped { await rollbackQuietly() } else { updateTransactionState(afterSuccessful: query.sql) }
            return summary
        } catch {
            if isWrapped {
                await rollbackQuietly()
            } else if transaction.isOpen {
                // A `COMMIT` the server refuses (a deferred constraint, a serialization failure)
                // has already rolled the work back.
                let isCommit = ["COMMIT", "END"].contains(SQLShaping.firstKeyword(in: query.sql) ?? "")
                transaction = isCommit && Self.map(error) is DatabaseServerError ? .none : .aborted
            }
            throw error
        }
    }

    /// Runs driver work as the session's one running statement: it can be cancelled, and it ends
    /// when the connection does.
    private func exclusively<T: Sendable>(
        _ statement: UUID, _ body: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let wait = AbandonableWait()
        runningStatement = statement
        runningWait = wait
        cancelRequested = false
        let result: Result<T, any Error>
        do {
            result = .success(try await wait.value(of: Task { try await body() }))
        } catch {
            if isGone || Self.endsConnection(error) { markLost() }
            result = .failure(error)
        }
        runningStatement = nil
        runningWait = nil
        if let cancelDelivery {
            isSettling = true
            await cancelDelivery.value
            isSettling = false
        }
        return try result.get()
    }

    /// Errors with which PostgreSQL ends the session: shutdown, crash, and the idle timeouts.
    private static func endsConnection(_ error: any Error) -> Bool {
        guard let code = (map(error) as? DatabaseServerError)?.code else {
            return false
        }
        return ["57P01", "57P02", "57P03", "57P04", "57P05", "25P03", "25P04"].contains(code)
    }

    private func run(_ query: PostgresQuery, into store: ResultStore) async throws -> ExecutionSummary {
        let shape = Self.readShape(query.sql)
        if shape.readsRows {
            let mayWriteInCTE = SQLShaping.firstKeyword(in: query.sql) == "WITH"
                && !SQLShaping.isReadOnlyStatement(query.sql)
            if !mayWriteInCTE { return try await stream(query, into: store) }
            if await store.rowLimit == nil { return try await stream(query, into: store) }
        }
        if let command = shape.returningCommand, await store.rowLimit == nil {
            return try await stream(query, into: store, returningCommand: command)
        }
        // A statement that changes data returns no rows, and the async query API does not expose
        // the command tag that carries the affected-row count. The future-based API does, and
        // collecting "no rows" costs nothing. Row-limited callers of a mutation with RETURNING
        // also use the command tag, so reaching their display limit does not interrupt the write.
        let result = try await connection.query(query, logger: logger).get()
        var summary = ExecutionSummary(commandTag: result.metadata.command)
        summary.affectedRows = result.metadata.rows
        if let first = result.rows.first {
            let columns = first.map { ResultColumn(
                name: $0.columnName, typeName: PostgresValueDecoder.typeName(oid: $0.dataType.rawValue)
            ) }
            await store.setColumns(columns)
            summary.columns = columns
            var batch: [[DatabaseValue]] = []
            for row in result.rows {
                batch.append(row.map(Self.decode))
            }
            let accepted = try await store.append(batch)
            summary.limitReached = !accepted
            summary.rowCount = await store.rowCount
        }
        await store.finish()
        return summary
    }

    /// Rows arrive in a pulled sequence: the server is only read as fast as the store takes rows.
    private func stream(
        _ query: PostgresQuery, into store: ResultStore, returningCommand: String? = nil
    ) async throws -> ExecutionSummary {
        let sequence = try await connection.query(query, logger: logger)
        let columns = sequence.columns.map { column in
            ResultColumn(
                name: column.name,
                typeName: PostgresValueDecoder.typeName(oid: column.dataType.rawValue),
                origin: nil,  // table OIDs are resolved to names when a result is made editable
                postgresSource: column.tableOID > 0 && column.columnAttributeNumber > 0
                    ? .init(tableOID: UInt32(column.tableOID), attribute: column.columnAttributeNumber) : nil
            )
        }
        await store.setColumns(columns)
        var summary = ExecutionSummary(columns: columns)
        var batch: [[DatabaseValue]] = []
        batch.reserveCapacity(256)
        var stopped = false
        do {
            for try await row in sequence {
                if stopped { continue }  // draining after a stop request
                batch.append(row.map(Self.decode))
                if batch.count >= 256 {
                    let accepted = try await store.append(batch)
                    batch.removeAll(keepingCapacity: true)
                    if !accepted {
                        stopped = true
                        summary.limitReached = true
                        await cancelRunning(markRequested: false)
                    }
                }
            }
            if !batch.isEmpty, !stopped {
                if try await store.append(batch) == false { summary.limitReached = true }
            }
        } catch {
            // Telling the server to stop ends the statement with "canceling statement"; that is
            // the expected end of a stopped stream, not an error to show.
            if !stopped { throw error }
        }
        summary.rowCount = await store.rowCount
        if let returningCommand {
            summary.commandTag = returningCommand
            if !stopped, !cancelRequested { summary.affectedRows = summary.rowCount }
        } else {
            summary.commandTag = "SELECT \(summary.rowCount)"
        }
        await store.finish()
        return summary
    }

    /// Statements that produce a result set and can be read incrementally. Everything else (DML,
    /// DDL, session commands) goes through the path that returns the command tag.
    private static func readShape(_ sql: String) -> (readsRows: Bool, returningCommand: String?) {
        guard let first = SQLShaping.firstKeyword(in: sql) else { return (false, nil) }
        let reads: Set<String> = ["SELECT", "TABLE", "VALUES", "SHOW", "EXPLAIN", "FETCH"]
        let writes: Set<String> = ["INSERT", "UPDATE", "DELETE", "MERGE"]
        if reads.contains(first) { return (true, nil) }
        guard first == "WITH" || writes.contains(first) else { return (false, nil) }
        let source = sql as NSString
        var command = first == "WITH" ? nil : first
        var depth = 0
        for token in SQLLexer(sql, dialect: .postgres).tokenize() where token.kind == .word || token.kind == .symbol {
            let text = source.substring(with: token.range)
            if token.kind == .symbol {
                if text == "(" { depth += 1 }
                if text == ")" { depth -= 1 }
                continue
            }
            guard depth == 0 else { continue }
            let word = text.uppercased()
            if command == nil {
                if reads.contains(word) { return (true, nil) }
                if writes.contains(word) { command = word }
            } else if word == "RETURNING" {
                return (false, command)
            }
        }
        return (false, nil)
    }

    private static func decode(_ cell: PostgresCell) -> DatabaseValue {
        PostgresValueDecoder.decode(
            oid: cell.dataType.rawValue, isBinary: cell.format == .binary,
            bytes: cell.bytes.map { Array($0.readableBytesView) }
        )
    }

    // MARK: - Transactions

    public func begin(_ options: TransactionOptions = TransactionOptions()) async throws {
        guard !readOnly else {
            throw DatabaseError.executionFailed("This connection is read-only; it has no transactions to keep.")
        }
        guard !transaction.isOpen else {
            throw DatabaseError.executionFailed("A transaction is already open.")
        }
        var statement = "BEGIN"
        if let isolation = options.isolation { statement += " ISOLATION LEVEL \(isolation.rawValue)" }
        if options.readOnly { statement += " READ ONLY" }
        try await simple(statement)
        transaction = .active(readOnly: options.readOnly)
    }

    public func commit() async throws {
        // The server answers `COMMIT` of a failed transaction with a rollback, and no error.
        guard transaction != .aborted else {
            throw DatabaseError.executionFailed("A statement in this transaction failed, so it can only be rolled back.")
        }
        let wasLost = isGone
        do {
            try await simple("COMMIT")
        } catch {
            if isConnectionLost, !wasLost { throw DatabaseError.commitUnconfirmed }
            if error is DatabaseServerError, !isConnectionLost { transaction = .none }
            throw error
        }
        transaction = .none
    }

    public func rollback() async throws {
        try await simple("ROLLBACK")
        transaction = .none
    }

    private func simple(_ statement: String) async throws {
        guard !isClosed else { throw DatabaseError.notConnected }
        guard !isGone else { markLost(); throw DatabaseError.connectionLost }
        guard !isRunning else {
            throw DatabaseError.executionFailed("A statement is running; cancel it first.")
        }
        let connection = connection, logger = logger
        do {
            try await exclusively(UUID()) {
                _ = try await connection.query(PostgresQuery(unsafeSQL: statement), logger: logger).get()
            }
        } catch {
            throw Self.map(error)
        }
    }

    private func rollbackQuietly() async {
        // Unstructured on purpose: if the caller was cancelled, this cleanup must still run.
        let connection = connection, logger = logger
        await Task {
            _ = try? await connection.query(PostgresQuery(unsafeSQL: "ROLLBACK"), logger: logger)
        }.value
    }

    private func updateTransactionState(afterSuccessful sql: String) {
        guard let keyword = SQLShaping.firstKeyword(in: sql) else { return }
        switch keyword {
        case "BEGIN", "START":
            transaction = .active(readOnly: SQLShaping.words(in: sql).words.contains("ONLY"))
        case "COMMIT", "END", "ABORT":
            transaction = .none
        case "ROLLBACK":
            // `ROLLBACK TO SAVEPOINT x` keeps the transaction open.
            let words = SQLShaping.words(in: sql).words
            if !words.contains("TO") { transaction = .none } else if case .aborted = transaction { transaction = .active(readOnly: false) }
        default:
            break
        }
    }

    // MARK: - Losing the connection

    private var isGone: Bool { isConnectionLost || connection.isClosed }

    private func markLost() {
        isConnectionLost = true
        if transaction.isOpen { transaction = .lost }
    }

    /// The socket closed. The driver normally fails the running statement with the server's
    /// reason; if it does not, the wait ends here.
    private func connectionDidClose() async {
        guard !isClosed else {
            return
        }
        markLost()
        guard let wait = runningWait else {
            return
        }
        try? await Task.sleep(for: .milliseconds(250))
        wait.abandon(DatabaseError.connectionLost)
    }

    /// Ends a connection the server can no longer be reached through.
    private func dropConnection() {
        guard !isClosed, !isConnectionLost else {
            return
        }
        markLost()
        let connection = connection, wait = runningWait
        Task {
            try? await connection.close()
        }
        Task {
            try? await Task.sleep(for: .milliseconds(250))
            wait?.abandon(DatabaseError.connectionLost)
        }
    }

    // MARK: - Cancelling and closing

    /// Asks the server to stop the running statement. Returns once the request has been sent,
    /// not once the statement has ended. Safe to call at any time and from any task.
    public func cancelRunning() async {
        await cancelRunning(markRequested: true)
    }

    private func cancelRunning(markRequested: Bool, statementID: UUID? = nil) async {
        guard let running = runningStatement, !isClosed, statementID == nil || statementID == running else { return }
        if markRequested { cancelRequested = true }
        if let cancelDelivery {
            return await cancelDelivery.value
        }
        let delivery = Task { await self.deliverCancel(to: running) }
        cancelDelivery = delivery
        await delivery.value
    }

    private func deliverCancel(to statement: UUID) async {
        defer { cancelDelivery = nil }
        do {
            try await AbandonableWait.run(limit: cancelDeliveryLimit) { try await self.sendCancel(statement) }
        } catch {
            // The helper may have gone stale; drop it so the next cancel reconnects.
            let helper = cancelConnection
            cancelConnection = nil
            Task { try? await helper?.close() }
            // A server that answered (too many connections, say) is alive, and so is the statement.
            // One that cannot be reached will never end it, and the user asked for it to end.
            guard cancelRequested, runningStatement == statement, !(Self.map(error) is DatabaseServerError) else {
                return
            }
            dropConnection()
            return
        }
        guard cancelRequested, runningStatement == statement else {
            return
        }
        Task { await self.dropConnectionIfServerIsDone(with: statement) }
    }

    /// After a delivered cancel: when the server says it is not running anything for this session
    /// while the statement here still waits, the answer was lost on the way (a new network, a
    /// restarted tunnel) and will not come.
    private func dropConnectionIfServerIsDone(with statement: UUID) async {
        var idleAnswers = 0
        while idleAnswers < 2 {
            try? await Task.sleep(for: cancelDeliveryLimit / 2)
            guard runningStatement == statement, !isClosed, !isConnectionLost else {
                return
            }
            let isBusy = try? await AbandonableWait.run(limit: cancelDeliveryLimit) { try await self.serverIsBusy() }
            idleAnswers = isBusy == false ? idleAnswers + 1 : 0
        }
        guard runningStatement == statement else {
            return
        }
        dropConnection()
    }

    private func sendCancel(_ statement: UUID) async throws {
        let helper = try await cancelHelper()
        guard !isClosed, runningStatement == statement else {
            return
        }
        _ = try await helper.query(
            PostgresQuery(unsafeSQL: "SELECT pg_cancel_backend(\(backendPID))"), logger: logger
        )
        .get()
    }

    private func serverIsBusy() async throws -> Bool {
        let helper = try await cancelHelper()
        let answer = try await helper.query(
            PostgresQuery(unsafeSQL: "SELECT 1 FROM pg_stat_activity WHERE pid = \(backendPID) AND state IN ('active', 'fastpath function call')"),
            logger: logger
        )
        .get()
        return !answer.rows.isEmpty
    }

    private func cancelHelper() async throws -> PostgresConnection {
        if let cancelConnection, !cancelConnection.isClosed { return cancelConnection }
        let helper = try await Self.openConnection(login: login, logger: logger)
        if isClosed {
            try? await helper.close()
            throw DatabaseError.notConnected
        }
        cancelConnection = helper
        return helper
    }

    public func close() async {
        guard !isClosed else { return }
        isClosed = true
        if transaction.isOpen { transaction = .lost }
        try? await cancelConnection?.close()
        cancelConnection = nil
        try? await connection.close()
    }

    // MARK: - Errors

    static func map(_ error: any Error) -> any Error {
        if let error = error as? PSQLError {
            if let info = error.serverInfo {
                return DatabaseServerError(
                    message: info[.message] ?? "\(error.code)",
                    code: info[.sqlState],
                    position: info[.position].flatMap(Int.init),
                    detail: info[.detail],
                    hint: info[.hint]
                )
            }
            return DatabaseError.executionFailed(Self.describe(error))
        }
        return error
    }

    private static func describe(_ error: PSQLError) -> String {
        switch error.code {
        case .connectionError: "Could not connect to the database server."
        case .sslUnsupported: "The server does not support TLS, and TLS is required for this connection."
        case .server: "The server reported an error."
        case .serverClosedConnection: "The server closed the connection."
        case .clientClosedConnection: "The connection was closed."
        default: "\(error.code)"
        }
    }
}

/// A process-wide counter for connection ids, used only in log metadata.
private final class ConnectionCounter: Sendable {
    private let storage = NIOLockedValueBox(0)
    func next() -> Int { storage.withLockedValue { $0 += 1; return $0 } }
}
