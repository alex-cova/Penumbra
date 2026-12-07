import Foundation
import GitIntelligence
import Synchronization
import Testing
@testable import Umbra

/// Every GitHub suite nests in here: `GitHubStubProtocol` holds process-wide state,
/// and `.serialized` only orders the tests below the suite that carries it.
@Suite(.serialized)
enum GitHubTests {}

enum GitHubFixtures {
    static let tokenJSON = """
        {"access_token":"synthetic-access","refresh_token":"synthetic-refresh","token_type":"bearer","expires_in":28800,"refresh_token_expires_in":15897600}
        """

    @MainActor
    static func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition() {
            guard ContinuousClock.now < deadline else {
                throw GitHubTransportError.connectionFailed
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    static func activeAccounts() throws -> GitHubMemoryCredentialStore {
        let store = GitHubMemoryCredentialStore()
        let response = try JSONDecoder().decode(GitHubTokenResponse.self, from: Data(tokenJSON.utf8))
        let pair = try GitHubTokenPair(response: response, now: Date())
        store.save(GitHubCredential(identity: GitHubIdentity(id: 42, login: "octocat"), tokens: pair))
        store.save(GitHubCredential(identity: GitHubIdentity(id: 21, login: "hubot"), tokens: pair))
        return store
    }

    static func body(_ request: URLRequest) -> String? {
        if let data = request.httpBody { return String(decoding: data, as: UTF8.self) }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var buffer = [UInt8](repeating: 0, count: 1024)
        var data = Data()
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count >= 0 else { return nil }
            guard count > 0 else { return String(decoding: data, as: UTF8.self) }
            data.append(contentsOf: buffer.prefix(count))
        }
    }
}

final class GitHubTestClock: Clock, Sendable {
    private struct State {
        var now = ContinuousClock.now
        var delays: [Duration] = []
    }

    private let state = Mutex(State())
    var now: ContinuousClock.Instant { state.withLock { $0.now } }
    var minimumResolution: Duration { .nanoseconds(1) }
    var delays: [Duration] { state.withLock { $0.delays } }

    func sleep(until deadline: ContinuousClock.Instant, tolerance: Duration?) async throws {
        try Task.checkCancellation()
        state.withLock {
            $0.delays.append($0.now.duration(to: deadline))
            $0.now = deadline
        }
    }
}

final class GitHubStubProtocol: URLProtocol, @unchecked Sendable {
    struct Response: Sendable {
        let body: Data
        let status: Int
        let headers: [String: String]
        let suspended: Bool

        init(_ body: String, status: Int = 200, headers: [String: String] = [:], suspended: Bool = false) {
            self.body = Data(body.utf8)
            self.status = status
            self.headers = headers
            self.suspended = suspended
        }
    }

    private struct State {
        var responses: [Response]
        var requests: [URLRequest] = []
        var stoppedRequests = 0
        var held: [(GitHubStubProtocol, Response)] = []
    }

    private static let state = Mutex(State(responses: []))

    /// Completes every suspended request that has not been cancelled.
    static func release() {
        let held = state.withLock { state in
            defer { state.held = [] }
            return state.held
        }
        for (loader, response) in held { loader.deliver(response) }
    }

    static func prepare(_ responses: [Response]) {
        state.withLock { $0 = State(responses: responses) }
    }

    static var requests: [URLRequest] { state.withLock { $0.requests } }

    static var stoppedRequests: Int { state.withLock { $0.stoppedRequests } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let next = Self.state.withLock { state -> Response? in
            state.requests.append(request)
            return state.responses.isEmpty ? nil : state.responses.removeFirst()
        }
        guard let next else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        guard !next.suspended else {
            Self.state.withLock { $0.held.append((self, next)) }
            return
        }
        deliver(next)
    }

    private func deliver(_ next: Response) {
        guard let url = request.url,
              let response = HTTPURLResponse(
                  url: url, statusCode: next.status, httpVersion: "HTTP/1.1", headerFields: next.headers
              )
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: next.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        Self.state.withLock { state in
            state.stoppedRequests += 1
            state.held.removeAll { $0.0 === self }
        }
    }
}

final class GitHubMemoryCredentialStore: GitHubCredentialStore {
    private let records = Mutex([Int64: GitHubCredential]())

    func identities() -> [GitHubIdentity] { records.withLock { $0.values.map(\.identity) } }
    func load(userID: Int64) -> GitHubCredential? { records.withLock { $0[userID] } }
    func save(_ credential: GitHubCredential) { records.withLock { $0[credential.identity.id] = credential } }
    func remove(userID: Int64) { records.withLock { _ = $0.removeValue(forKey: userID) } }
}

struct FixtureRemotes: GitRunning {
    func run(
        _ arguments: [String], in directory: URL, stdin: Data?, environment: [String: String]?,
        onProgress: GitProgressHandler?
    ) async throws -> GitOutput {
        guard arguments == ["--no-optional-locks", "remote", "-v"] else { throw GitError.invalidRequest("Unexpected fixture command") }
        let output = """
            origin\thttps://github.com/octocat/fork.git (fetch)
            origin\thttps://example.test/octocat/fork.git (push)
            upstream\tgit@github.com:example/repo.git (fetch)
            upstream\tgit@github.com:example/repo.git (push)
            """
        return GitOutput(stdout: Data(output.utf8), stderr: "")
    }
}
