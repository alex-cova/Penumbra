import Foundation

/// A page whose items can be collected across pages.
protocol GitHubListPayload: Decodable {
    associatedtype Item
    var items: [Item] { get }
}

extension Array: GitHubListPayload where Element: Decodable {
    var items: [Element] { self }
}

struct GitHubList<Item: Sendable>: Sendable {
    let items: [Item]
    /// More exists on GitHub than was read.
    let incomplete: Bool
}

/// The app's one reader of GitHub resources. It shares identical requests between windows,
/// runs one request at a time per account, and keeps a byte-bounded cache for revalidation.
actor GitHubReadClient {
    private struct Key: Hashable {
        let userID: Int64
        let route: GitHubRoute
    }

    private struct Entry {
        let page: GitHubPage
        var used: UInt64
    }

    private struct Flight {
        let id = UUID()
        let token: @Sendable () async throws -> String
        var task: Task<Void, Never>?
        var waiters: [UUID: CheckedContinuation<GitHubPage, Error>] = [:]
    }

    static let maximumQueued = 32

    private let transport: GitHubTransport
    private let now: @Sendable () -> Date
    private let byteLimit: Int
    private var entries: [Key: Entry] = [:]
    private(set) var cachedBytes = 0
    private var uses: UInt64 = 0
    private var holds: [Int64: Date] = [:]
    private var flights: [Key: Flight] = [:]
    private var queues: [Int64: [Key]] = [:]
    private var running: [Int64: UUID] = [:]

    init(transport: GitHubTransport, byteLimit: Int = 16 * 1024 * 1024, now: @escaping @Sendable () -> Date = { Date() }) {
        self.transport = transport
        self.byteLimit = byteLimit
        self.now = now
    }

    /// Drops everything private to an account. Reads waiting on it end as cancelled.
    func invalidate(userID: Int64) {
        for key in entries.keys where key.userID == userID { remove(key) }
        holds.removeValue(forKey: userID)
        queues.removeValue(forKey: userID)
        for (key, flight) in flights where key.userID == userID {
            flights.removeValue(forKey: key)
            flight.task?.cancel()
            for waiter in flight.waiters.values { waiter.resume(throwing: CancellationError()) }
        }
        // A running request keeps its slot until it has actually stopped.
        pump(userID)
    }

    func repository<C: Clock>(
        _ remote: GitHubRemote, userID: Int64, accounts: GitHubAccounts<C>
    ) async throws -> GitHubRepositoryMetadata where C.Duration == Duration {
        try await read(GitHubRepositoryMetadata.self, .repository(remote), userID: userID, accounts: accounts)
            .value.validated()
    }

    func read<Value: Decodable & Sendable, C: Clock>(
        _ type: Value.Type, _ route: GitHubRoute, userID: Int64, accounts: GitHubAccounts<C>
    ) async throws -> (value: Value, page: GitHubPage) where C.Duration == Duration {
        let key = Key(userID: userID, route: route)
        let page = try await fetch(key) { try await accounts.accessToken(userID: userID) }
        do {
            return (try JSONDecoder().decode(type, from: page.body), page)
        } catch {
            remove(key)
            throw GitHubTransportError.invalidPayload
        }
    }

    func allPages<Payload: GitHubListPayload & Sendable, C: Clock>(
        _ type: Payload.Type, userID: Int64, accounts: GitHubAccounts<C>, maximumPages: Int = 10,
        route: @Sendable (Int) -> GitHubRoute
    ) async throws -> GitHubList<Payload.Item> where C.Duration == Duration, Payload.Item: Sendable {
        var items: [Payload.Item] = []
        var number = 1
        while true {
            let result = try await read(type, route(number), userID: userID, accounts: accounts)
            items += result.value.items
            guard let next = result.page.nextPage else {
                return GitHubList(items: items, incomplete: result.page.truncated)
            }
            guard next == number + 1, number < maximumPages else { return GitHubList(items: items, incomplete: true) }
            number = next
        }
    }

    // MARK: Requests

    private func fetch(_ key: Key, token: @escaping @Sendable () async throws -> String) async throws -> GitHubPage {
        let waiter = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if flights[key] == nil {
                    guard queues[key.userID, default: []].count < Self.maximumQueued else {
                        continuation.resume(throwing: GitHubTransportError.busy)
                        return
                    }
                    flights[key] = Flight(token: token)
                    queues[key.userID, default: []].append(key)
                }
                flights[key]?.waiters[waiter] = continuation
                pump(key.userID)
            }
        } onCancel: {
            Task { await self.detach(waiter, from: key) }
        }
    }

    /// The request stops once nobody is waiting for it.
    private func detach(_ waiter: UUID, from key: Key) {
        guard let continuation = flights[key]?.waiters.removeValue(forKey: waiter) else { return }
        continuation.resume(throwing: CancellationError())
        guard let flight = flights[key], flight.waiters.isEmpty else { return }
        flights.removeValue(forKey: key)
        queues[key.userID]?.removeAll { $0 == key }
        flight.task?.cancel()
    }

    private func pump(_ userID: Int64) {
        guard running[userID] == nil, let key = queues[userID]?.first, let flight = flights[key] else { return }
        queues[userID]?.removeFirst()
        running[userID] = flight.id
        let id = flight.id
        let token = flight.token
        flights[key]?.task = Task {
            let result: Result<GitHubPage, Error>
            do {
                result = .success(try await self.perform(key, token: token))
            } catch {
                result = .failure(error)
            }
            self.finish(key, id: id, result: result)
        }
    }

    private func perform(_ key: Key, token: @Sendable () async throws -> String) async throws -> GitHubPage {
        if let until = holds[key.userID] {
            if until > now() { throw GitHubTransportError.rateLimited(until: until) }
            holds.removeValue(forKey: key.userID)
        }
        let accessToken = try await token()
        try Task.checkCancellation()
        return try await transport.page(key.route, accessToken: accessToken, cached: entries[key]?.page)
    }

    private func finish(_ key: Key, id: UUID, result: Result<GitHubPage, Error>) {
        if running[key.userID] == id { running.removeValue(forKey: key.userID) }
        defer { pump(key.userID) }
        // A detached or invalidated flight publishes nothing and caches nothing.
        guard let flight = flights[key], flight.id == id else { return }
        flights.removeValue(forKey: key)
        switch result {
        case .success(let page):
            store(page, for: key)
        case .failure(GitHubTransportError.rateLimited(let until)):
            holds[key.userID] = max(until, holds[key.userID] ?? .distantPast)
        case .failure(GitHubTransportError.httpStatus(401)):
            invalidate(userID: key.userID)
        case .failure(GitHubTransportError.httpStatus(403)), .failure(GitHubTransportError.httpStatus(404)):
            remove(key)
        case .failure:
            break
        }
        for waiter in flight.waiters.values { waiter.resume(with: result) }
    }

    // MARK: Cache

    private func store(_ page: GitHubPage, for key: Key) {
        remove(key)
        guard page.etag != nil, page.body.count <= byteLimit else { return }
        uses &+= 1
        entries[key] = Entry(page: page, used: uses)
        cachedBytes += page.body.count
        while cachedBytes > byteLimit, let oldest = entries.min(by: { $0.value.used < $1.value.used })?.key {
            remove(oldest)
        }
    }

    private func remove(_ key: Key) {
        guard let entry = entries.removeValue(forKey: key) else { return }
        cachedBytes -= entry.page.body.count
    }
}
