import Foundation
import Testing
@testable import Umbra

extension GitHubTests {
    struct ReadClient {
        private struct Branch: Decodable, Sendable { let name: String }

        private static let repositoryJSON =
            #"{"id":25,"full_name":"Octocat/Example","default_branch":"main","visibility":"private","archived":false}"#

        private func fixture(
            byteLimit: Int = 16 * 1024 * 1024
        ) throws -> (GitHubReadClient, GitHubAccounts<ContinuousClock>, GitHubRemote) {
            let transport = GitHubTransport(protocolClasses: [GitHubStubProtocol.self])
            let accounts = GitHubAccounts(
                transport: transport, clientID: "test", clock: ContinuousClock(),
                store: try GitHubFixtures.activeAccounts()
            )
            let remote = try #require(GitHubRemote(fetchURL: "https://github.com/octocat/example"))
            return (GitHubReadClient(transport: transport, byteLimit: byteLimit), accounts, remote)
        }

        private func link(_ url: String) -> [String: String] { ["Link": "<\(url)>; rel=\"next\""] }

        @Test func followsPagesByNumberAndBuildsEveryRequestFromTheRoute() async throws {
            GitHubStubProtocol.prepare([
                .init(#"[{"name":"a"}]"#, headers: link("https://api.github.com/repositories/25/branches?per_page=100&page=2")),
                .init(#"[{"name":"b"}]"#)
            ])
            let (client, accounts, remote) = try fixture()
            let list = try await client.allPages([Branch].self, userID: 42, accounts: accounts) {
                .branches(remote, page: $0)
            }
            #expect(list.items.map(\.name) == ["a", "b"])
            #expect(!list.incomplete)
            #expect(GitHubStubProtocol.requests.map { $0.url?.absoluteString } == [
                "https://api.github.com/repos/octocat/example/branches?per_page=100&page=1",
                "https://api.github.com/repos/octocat/example/branches?per_page=100&page=2"
            ])
        }

        @Test(arguments: [
            "https://example.test/repos/octocat/example/branches?page=2",
            "http://api.github.com/repos/octocat/example/branches?page=2",
            "https://user@api.github.com/repos/octocat/example/branches?page=2",
            "https://api.github.com/repos/octocat/other/branches?page=2",
            "https://api.github.com/repos/octocat/example/branches?page=2&token=x",
            "https://api.github.com/repos/octocat/example/branches?page=9",
            "https://api.github.com/repositories/25/issues?page=2"
        ])
        func anUntrustedNextLinkEndsTheListAsIncomplete(target: String) async throws {
            GitHubStubProtocol.prepare([.init(#"[{"name":"a"}]"#, headers: link(target))])
            let (client, accounts, remote) = try fixture()
            let list = try await client.allPages([Branch].self, userID: 42, accounts: accounts) {
                .branches(remote, page: $0)
            }
            #expect(list.items.count == 1)
            #expect(list.incomplete)
            #expect(GitHubStubProtocol.requests.count == 1)
        }

        @Test func stopsAtThePageBudget() async throws {
            GitHubStubProtocol.prepare([
                .init("[]", headers: link("https://api.github.com/repos/octocat/example/branches?page=2"))
            ])
            let (client, accounts, remote) = try fixture()
            let list = try await client.allPages([Branch].self, userID: 42, accounts: accounts, maximumPages: 1) {
                .branches(remote, page: $0)
            }
            #expect(list.incomplete)
        }

        @Test func contentRoutesEncodeEachComponentAndRefuseTraversal() throws {
            let remote = try #require(GitHubRemote(fetchURL: "https://github.com/octocat/example"))
            let sha = String(repeating: "a", count: 40)
            let url = try GitHubRoute.contents(remote, path: ["dir name", "q?#%.txt"], ref: sha).url()
            #expect(url.absoluteString
                == "https://api.github.com/repos/octocat/example/contents/dir%20name/q%3F%23%25.txt?ref=\(sha)")
            for path in [[".."], ["a", ""], ["a/b"], ["a\nb"], ["."]] {
                #expect(throws: GitHubTransportError.invalidRequest) {
                    try GitHubRoute.contents(remote, path: path, ref: sha).url()
                }
            }
            #expect(throws: GitHubTransportError.invalidRequest) {
                try GitHubRoute.contents(remote, path: [], ref: "main").url()
            }
        }

        @Test func evictsTheLeastRecentlyUsedBytesFirst() async throws {
            let size = Self.repositoryJSON.utf8.count
            let tagged = GitHubStubProtocol.Response(Self.repositoryJSON, headers: ["ETag": "\"v\""])
            GitHubStubProtocol.prepare([tagged, tagged, tagged, tagged])
            let (client, accounts, _) = try fixture(byteLimit: size * 2)
            let remotes = try ["a", "b", "c"].map {
                try #require(GitHubRemote(fetchURL: "https://github.com/octocat/\($0)"))
            }
            for remote in remotes { _ = try await client.repository(remote, userID: 42, accounts: accounts) }
            #expect(await client.cachedBytes == size * 2)
            _ = try await client.repository(remotes[0], userID: 42, accounts: accounts)
            #expect(GitHubStubProtocol.requests.last?.value(forHTTPHeaderField: "If-None-Match") == nil)
        }

        @Test @MainActor func identicalReadsShareOneRequestUntilTheLastOneLeaves() async throws {
            GitHubStubProtocol.prepare([.init(Self.repositoryJSON, suspended: true)])
            let (client, accounts, remote) = try fixture()
            let first = Task { try await client.repository(remote, userID: 42, accounts: accounts) }
            let second = Task { try await client.repository(remote, userID: 42, accounts: accounts) }
            try await GitHubFixtures.waitUntil { GitHubStubProtocol.requests.count == 1 }
            try await Task.sleep(for: .milliseconds(50))
            first.cancel()
            await #expect(throws: CancellationError.self) { try await first.value }
            #expect(GitHubStubProtocol.stoppedRequests == 0)
            GitHubStubProtocol.release()
            #expect(try await second.value.id == 25)
            #expect(GitHubStubProtocol.requests.count == 1)
        }

        @Test @MainActor func cancellingEverySubscriberStopsTheRequestAndFreesTheSlot() async throws {
            GitHubStubProtocol.prepare([.init("", suspended: true), .init(Self.repositoryJSON)])
            let (client, accounts, remote) = try fixture()
            let only = Task { try await client.repository(remote, userID: 42, accounts: accounts) }
            try await GitHubFixtures.waitUntil { GitHubStubProtocol.requests.count == 1 }
            only.cancel()
            await #expect(throws: CancellationError.self) { try await only.value }
            try await GitHubFixtures.waitUntil { GitHubStubProtocol.stoppedRequests > 0 }
            #expect(try await client.repository(remote, userID: 42, accounts: accounts).id == 25)
        }

        @Test @MainActor func oneRequestRunsPerAccountAndTheQueueIsBounded() async throws {
            GitHubStubProtocol.prepare([.init("", suspended: true), .init("", suspended: true)])
            let (client, accounts, _) = try fixture()
            var tasks: [Task<GitHubRepositoryMetadata, Error>] = []
            defer { tasks.forEach { $0.cancel() } }
            func start(_ name: String, userID: Int64) throws {
                let remote = try #require(GitHubRemote(fetchURL: "https://github.com/octocat/\(name)"))
                tasks.append(Task { try await client.repository(remote, userID: userID, accounts: accounts) })
            }
            try start("running", userID: 42)
            try await GitHubFixtures.waitUntil { GitHubStubProtocol.requests.count == 1 }
            for index in 0..<GitHubReadClient.maximumQueued { try start("queued\(index)", userID: 42) }
            try await Task.sleep(for: .milliseconds(100))
            #expect(GitHubStubProtocol.requests.count == 1)
            let extra = try #require(GitHubRemote(fetchURL: "https://github.com/octocat/extra"))
            await #expect(throws: GitHubTransportError.busy) {
                try await client.repository(extra, userID: 42, accounts: accounts)
            }
            // Another account is not held up by this one.
            try start("other", userID: 21)
            try await GitHubFixtures.waitUntil { GitHubStubProtocol.requests.count == 2 }
        }

        @Test @MainActor func invalidatingAnAccountEndsItsReads() async throws {
            GitHubStubProtocol.prepare([.init("", suspended: true)])
            let (client, accounts, remote) = try fixture()
            let reading = Task { try await client.repository(remote, userID: 42, accounts: accounts) }
            try await GitHubFixtures.waitUntil { GitHubStubProtocol.requests.count == 1 }
            await client.invalidate(userID: 42)
            await #expect(throws: CancellationError.self) { try await reading.value }
            try await GitHubFixtures.waitUntil { GitHubStubProtocol.stoppedRequests > 0 }
        }
    }
}
