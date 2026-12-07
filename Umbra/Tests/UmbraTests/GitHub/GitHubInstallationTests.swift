import Foundation
import Testing
@testable import Umbra

extension GitHubTests {
    struct Installations {
        private func access(_ responses: [GitHubStubProtocol.Response]) async throws -> GitHubAppAccess {
            GitHubStubProtocol.prepare(responses)
            let transport = GitHubTransport(protocolClasses: [GitHubStubProtocol.self])
            let accounts = GitHubAccounts(
                transport: transport, clientID: "test", clock: ContinuousClock(),
                store: try GitHubFixtures.activeAccounts()
            )
            let remote = try #require(GitHubRemote(fetchURL: "https://github.com/octocat/example"))
            return try await GitHubReadClient(transport: transport)
                .appAccess(to: remote, userID: 42, accounts: accounts)
        }

        private func installations(_ selection: String, login: String = "Octocat") -> GitHubStubProtocol.Response {
            .init(#"{"total_count":1,"installations":[{"id":7,"account":{"login":"\#(login)","type":"User"},"repository_selection":"\#(selection)"}]}"#)
        }

        private func repositories(_ name: String, headers: [String: String] = [:]) -> GitHubStubProtocol.Response {
            .init(#"{"total_count":1,"repositories":[{"id":25,"full_name":"\#(name)"}]}"#, headers: headers)
        }

        @Test func anInstallationForAllRepositoriesCoversWithoutListingThem() async throws {
            #expect(try await access([installations("all")]) == .covered)
            #expect(GitHubStubProtocol.requests.count == 1)
        }

        @Test func aSelectedInstallationMustNameTheRepository() async throws {
            #expect(try await access([installations("selected"), repositories("Octocat/Example")]) == .covered)
            #expect(GitHubStubProtocol.requests.last?.url?.path == "/user/installations/7/repositories")
            let missing = try await access([installations("selected"), repositories("Octocat/Other")])
            guard case .repositoryNotSelected(let installation) = missing else {
                Issue.record("Expected an unselected repository, got \(missing)")
                return
            }
            #expect(installation.settingsURL?.absoluteString == "https://github.com/settings/installations/7")
        }

        @Test func anOwnerWithoutAnInstallationRequiresOne() async throws {
            #expect(try await access([installations("all", login: "someone-else")])
                == .installationRequired(owner: "octocat"))
        }

        @Test func anIncompleteListConfirmsNothing() async throws {
            let truncated = ["Link": "<https://example.test/next>; rel=\"next\""]
            #expect(try await access([installations("selected"), repositories("Octocat/Other", headers: truncated)])
                == .unconfirmed)
        }

        @Test func organizationSettingsUseTheOrganizationPageAndRefuseOddLogins() {
            func installation(_ login: String) -> GitHubInstallation {
                GitHubInstallation(id: 7, account: .init(login: login, type: "Organization"), repositorySelection: "selected")
            }
            #expect(installation("acme").settingsURL?.absoluteString
                == "https://github.com/organizations/acme/settings/installations/7")
            #expect(installation("a/../b").settingsURL == nil)
        }

        @Test func errorsMapToOneRecoveryEach() {
            #expect(GitHubFailure(CancellationError()) == .cancelled)
            #expect(GitHubFailure(GitHubTransportError.connectionFailed) == .offline)
            #expect(GitHubFailure(GitHubTransportError.httpStatus(401)) == .sessionExpired)
            #expect(GitHubFailure(GitHubAccountError.signedOut) == .sessionExpired)
            #expect(GitHubFailure(GitHubTransportError.httpStatus(403)) == .insufficientPermission)
            #expect(GitHubFailure(GitHubTransportError.httpStatus(404)) == .notFoundOrHidden)
            #expect(GitHubFailure(GitHubTransportError.httpStatus(500)) == .serverFailure)
            #expect(GitHubFailure.notFoundOrHidden.recovery == .retry)
            #expect(GitHubFailure.installationRequired(owner: "acme").recovery == .installApp)
            #expect(!GitHubFailure.notFoundOrHidden.message.contains("does not exist"))
        }

        @Test @MainActor func aHiddenRepositoryExplainsTheMissingInstallation() async throws {
            let workspace = IDEWorkspace()
            defer { workspace.teardown() }
            let model = workspace.github
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            model.updateRepository(.init(root: directory, runner: FixtureRemotes()), upstream: "origin/main")
            model.activate()
            try await GitHubFixtures.waitUntil { !model.discovering }
            GitHubStubProtocol.prepare([
                .init("", status: 404),
                .init(#"{"total_count":0,"installations":[]}"#)
            ])
            let transport = GitHubTransport(protocolClasses: [GitHubStubProtocol.self])
            let service = GitHubAccounts(
                transport: transport, clientID: "test", clock: ContinuousClock(),
                store: try GitHubFixtures.activeAccounts()
            )
            let accounts = IDEGitHubAccounts(service: service, transport: transport)
            await accounts.reload()
            model.selectAccount(42)
            await model.loadMetadata(using: accounts)
            #expect(model.failure == .installationRequired(owner: "octocat"))
            #expect(!model.loading)
        }
    }
}
