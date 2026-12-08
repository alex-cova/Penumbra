import Foundation
import JavaIntelligence
import Testing
@testable import Umbra

extension GitHubTests {
    @MainActor struct Browse {
        private static let sha = String(repeating: "a", count: 40)
        private static let installationsJSON =
            #"{"installations":[{"id":7,"account":{"login":"octocat","type":"User"},"repository_selection":"all"}]}"#
        private static let repositoriesJSON =
            #"{"repositories":[{"id":25,"full_name":"Octocat/Example","private":true,"default_branch":"main"}]}"#
        private static let branchesJSON = #"[{"name":"main","commit":{"sha":"\#(sha)"}}]"#
        private static let listingJSON = """
            [{"type":"file","name":"readme.md","size":5,"download_url":"https://example.test/readme"},
             {"type":"file","name":"vendored","size":0,"download_url":null},
             {"type":"symlink","name":"link","size":3,"download_url":"https://example.test/link"},
             {"type":"file","name":"huge.bin","size":1048577,"download_url":"https://example.test/huge"},
             {"type":"dir","name":"src","size":0,"download_url":null}]
            """

        private let cache = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathComponent("github-blobs")

        private func model(_ responses: [GitHubStubProtocol.Response]) async throws -> IDEGitHubBrowseModel {
            GitHubStubProtocol.prepare(responses)
            let transport = GitHubTransport(protocolClasses: [GitHubStubProtocol.self])
            let service = GitHubAccounts(
                transport: transport, clientID: "test", clock: ContinuousClock(),
                store: try GitHubFixtures.activeAccounts()
            )
            let accounts = IDEGitHubAccounts(service: service, transport: transport)
            await accounts.reload()
            return IDEGitHubBrowseModel(accounts: accounts, cacheRoot: cache)
        }

        private func opened() async throws -> IDEGitHubBrowseModel {
            let model = try await model([
                .init(Self.installationsJSON), .init(Self.repositoriesJSON),
                .init(Self.branchesJSON), .init(Self.listingJSON),
                .init(#"{"type":"file","name":"readme.md","size":5,"encoding":"base64","content":"aGVs\nbG8=\n"}"#)
            ])
            model.selectAccount(42)
            try await GitHubFixtures.waitUntil { !model.loading && !model.repositories.isEmpty }
            model.selectRepository(model.repositories.first)
            try await GitHubFixtures.waitUntil { !model.loading && !model.entries.isEmpty }
            return model
        }

        @Test func walksFromAccountToAReadOnlyCopyOfAFile() async throws {
            defer { try? FileManager.default.removeItem(at: cache.deletingLastPathComponent()) }
            let model = try await opened()
            #expect(model.branch == "main")
            #expect(model.entries.map(\.name) == ["src", "huge.bin", "link", "readme.md", "vendored"])
            #expect(model.entries.last?.kind == .submodule)

            for name in ["vendored", "link", "huge.bin"] {
                let entry = try #require(model.entries.first { $0.name == name })
                #expect(await model.file(entry) == nil)
                #expect(model.notice != nil)
            }
            #expect(GitHubStubProtocol.requests.count == 4)

            let readme = try #require(model.entries.first { $0.name == "readme.md" })
            let url = try #require(await model.file(readme))
            #expect(try String(contentsOf: url, encoding: .utf8) == "hello")
            #expect(JavaAttachedSources.isInCache(url))
            #expect(GitHubStubProtocol.requests.allSatisfy { $0.url?.host == "api.github.com" })
            #expect(GitHubStubProtocol.requests.last?.url?.query == "ref=\(Self.sha)")
        }

        @Test func anEmptyRepositorySaysSoAndAsksForNoTree() async throws {
            let model = try await model([
                .init(Self.installationsJSON), .init(Self.repositoriesJSON), .init("[]")
            ])
            model.selectAccount(42)
            try await GitHubFixtures.waitUntil { !model.loading && !model.repositories.isEmpty }
            model.selectRepository(model.repositories.first)
            try await GitHubFixtures.waitUntil { !model.loading }
            #expect(model.isEmptyRepository)
            #expect(GitHubStubProtocol.requests.count == 3)
        }

        @Test func switchingAccountDropsWhatWasLoading() async throws {
            let model = try await model([
                .init(Self.installationsJSON, suspended: true), .init(#"{"installations":[]}"#)
            ])
            model.selectAccount(42)
            try await GitHubFixtures.waitUntil { GitHubStubProtocol.requests.count == 1 }
            model.selectAccount(21)
            try await GitHubFixtures.waitUntil { !model.loading }
            GitHubStubProtocol.release()
            try await Task.sleep(for: .milliseconds(50))
            #expect(model.userID == 21)
            #expect(model.installations.isEmpty)
            #expect(model.repositories.isEmpty)
        }

        @Test func cloneAddressesComeFromTheValidatedNames() throws {
            let remote = try #require(GitHubRemote(fetchURL: "https://github.com/Octocat/Example"))
            #expect(GitHubCloneProtocol.https.url(for: remote) == "https://github.com/octocat/example.git")
            #expect(GitHubCloneProtocol.ssh.url(for: remote) == "git@github.com:octocat/example.git")
            let clone = IDEGitCloneModel(networkSession: "test", clipboard: GitHubCloneProtocol.ssh.url(for: remote))
            #expect(clone.url == "git@github.com:octocat/example.git")
            #expect(clone.name == "example")
        }

        @Test func theCloningAccountIsPreselectedWhileSignedIn() async throws {
            let suite = "github-hints-\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let remote = try #require(GitHubRemote(fetchURL: "https://github.com/octocat/fork"))
            var hints = GitHubAccountHints()
            hints.defaults = defaults
            hints.remember(21, for: remote)

            let workspaceModel = IDEGitHubWorkspaceModel()
            workspaceModel.hints = hints
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            workspaceModel.updateRepository(.init(root: root, runner: FixtureRemotes()), upstream: "origin/main")
            workspaceModel.activate()
            try await GitHubFixtures.waitUntil { !workspaceModel.discovering }
            let both = [GitHubIdentity(id: 21, login: "hubot"), GitHubIdentity(id: 42, login: "octocat")]
            #expect(workspaceModel.accountID(both) == 21)
            let others = [GitHubIdentity(id: 1, login: "a"), GitHubIdentity(id: 2, login: "b")]
            #expect(workspaceModel.accountID(others) == nil)
        }
    }
}
