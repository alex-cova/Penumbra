import Foundation
import GitIntelligence
import Testing
@testable import Umbra

@MainActor
private final class FakePublishWorkspace: GitHubPublishWorkspace {
    var repositoryID: GitRepositoryID? = GitRepositoryID(
        workTree: URL(fileURLWithPath: "/tmp/project"), gitDirectory: URL(fileURLWithPath: "/tmp/project/.git")
    )
    var current: GitHubPublishHead? = GitHubPublishHead(branch: "main", commit: "abc", commitCount: 2)
    var configured: [GitRemote] = []
    var trusted = true
    var pushFailure: GitHubPublishError?
    /// What git reports for a push, when configuration makes it differ from the remote's address.
    var rewrittenPushURLs: [String]?
    private(set) var added: [String] = []
    private(set) var pushes: [String] = []

    func head() async -> GitHubPublishHead? { current }
    func remotes() async throws -> [GitRemote] { configured }
    func confirmTrusted() async -> Bool { trusted }

    func addRemote(name: String, url: String) async throws {
        added.append("\(name) \(url)")
        configured.append(GitRemote(name: name, fetchURL: url, pushURL: url))
    }

    func pushURLs(remote: String) async throws -> [String] {
        rewrittenPushURLs ?? configured.filter { $0.name == remote }.map(\.pushURL)
    }

    func push(remote: String, branch: String, commit: String, destinations: [String]) async throws {
        if let pushFailure { throw pushFailure }
        pushes.append("\(remote) \(commit):\(branch)")
    }

    func cancel() {}
}

extension GitHubTests {
    @MainActor struct Publish {
        private static let installations = #"{"installations":[]}"#

        private static func repository(visibility: String = "private") -> String {
            #"{"id":9,"full_name":"Octocat/Example","default_branch":"main","visibility":"\#(visibility)","archived":false}"#
        }

        private final class Clock { var now = Date(timeIntervalSince1970: 1_000) }

        private func model(
            _ responses: [GitHubStubProtocol.Response], workspace: FakePublishWorkspace, clock: Clock = Clock()
        ) async throws -> IDEGitHubPublishModel {
            GitHubStubProtocol.prepare([.init(Self.installations)] + responses)
            let transport = GitHubTransport(protocolClasses: [GitHubStubProtocol.self])
            let service = GitHubAccounts(
                transport: transport, clientID: "test", clock: ContinuousClock(),
                store: try GitHubFixtures.activeAccounts()
            )
            let accounts = IDEGitHubAccounts(service: service, transport: transport)
            await accounts.reload()
            let model = IDEGitHubPublishModel(
                accounts: accounts, workspace: workspace, folderName: "Example", now: { clock.now }
            )
            await model.load()
            await model.selectAccount(42)
            return model
        }

        private var posts: [URLRequest] { GitHubStubProtocol.requests.filter { $0.httpMethod == "POST" } }

        @Test func createsThenAddsTheRemoteThenPushes() async throws {
            let workspace = FakePublishWorkspace()
            let model = try await model([.init(Self.repository(), status: 201)], workspace: workspace)
            await model.publish(try #require(model.approve()))
            #expect(model.failure == nil)
            #expect(model.step == .pushed)
            #expect(workspace.added == ["origin https://github.com/Octocat/Example.git"])
            #expect(workspace.pushes == ["origin abc:main"])
            let post = try #require(posts.first)
            #expect(post.url?.absoluteString == "https://api.github.com/user/repos")
            #expect(GitHubFixtures.body(post)?.contains(#""private":true"#) == true)
            #expect(!model.isValid)
        }

        @Test func aTakenOriginIsLeftAlone() async throws {
            let workspace = FakePublishWorkspace()
            workspace.configured = [GitRemote(name: "origin", fetchURL: "https://example.test/x", pushURL: "x")]
            let model = try await model([], workspace: workspace)
            #expect(model.remoteName == "github")
        }

        @Test func nothingIsSentWithoutAValidApproval() async throws {
            let workspace = FakePublishWorkspace()
            let clock = Clock()
            let model = try await model([], workspace: workspace, clock: clock)

            // Never confirmed.
            _ = model.approve()
            #expect(posts.isEmpty)

            // Expired.
            let stale = try #require(model.approve())
            clock.now += GitHubApproval.lifetime + 1
            await model.publish(stale)
            #expect(model.failure == .approvalExpired)

            // The commit moved.
            let moved = try #require(model.approve())
            workspace.current = GitHubPublishHead(branch: "main", commit: "def", commitCount: 3)
            await model.publish(moved)
            #expect(model.failure == .changedSinceConfirmation)

            // The repository was not trusted.
            workspace.trusted = false
            await model.publish(try #require(model.approve()))
            #expect(model.failure == .notTrusted)

            #expect(posts.isEmpty)
            #expect(workspace.added.isEmpty)
            #expect(workspace.pushes.isEmpty)
        }

        @Test(arguments: [
            ["git@elsewhere.example:other/repo.git"],
            ["https://github.com/someone/else.git"],
            ["https://github.com/Octocat/Example.git", "https://example.test/mirror.git"],
            [],
        ])
        func nothingIsPushedWhenGitWouldSendItElsewhere(_ destinations: [String]) async throws {
            let workspace = FakePublishWorkspace()
            workspace.rewrittenPushURLs = destinations
            let model = try await model([.init(Self.repository(), status: 201)], workspace: workspace)
            await model.publish(try #require(model.approve()))
            #expect(model.failure == .pushesElsewhere("origin"))
            #expect(workspace.pushes.isEmpty)
            #expect(model.step == .remoteAdded)
        }

        @Test func anAddressRewrittenToTheSameRepositoryIsPushed() async throws {
            let workspace = FakePublishWorkspace()
            workspace.rewrittenPushURLs = ["git@github.com:octocat/example.git"]
            let model = try await model([.init(Self.repository(), status: 201)], workspace: workspace)
            await model.publish(try #require(model.approve()))
            #expect(model.failure == nil)
            #expect(workspace.pushes == ["origin abc:main"])
        }

        @Test func anApprovalWorksOnce() async throws {
            let workspace = FakePublishWorkspace()
            workspace.pushFailure = .git("rejected")
            let model = try await model([.init(Self.repository(), status: 201)], workspace: workspace)
            let approval = try #require(model.approve())
            await model.publish(approval)
            await model.publish(approval)
            #expect(model.failure == .approvalExpired)
            #expect(posts.count == 1)
        }

        @Test func aFailedPushResumesWithoutCreatingAgain() async throws {
            let workspace = FakePublishWorkspace()
            workspace.pushFailure = .git("rejected")
            let model = try await model(
                [.init(Self.repository(), status: 201), .init("", status: 404)], workspace: workspace
            )
            await model.publish(try #require(model.approve()))
            #expect(model.failure == .git("rejected"))
            #expect(model.step == .remoteAdded)

            workspace.pushFailure = nil
            await model.publish(try #require(model.approve()))
            #expect(model.step == .pushed)
            #expect(posts.count == 1)
            #expect(workspace.added.count == 1)
        }

        @Test func aTakenNameIsUsedOnlyWhenEmptyWithTheChosenVisibility() async throws {
            let adopted = FakePublishWorkspace()
            var model = try await model(
                [.init("", status: 422), .init(Self.repository()), .init("[]")], workspace: adopted
            )
            await model.publish(try #require(model.approve()))
            #expect(model.reusedExisting)
            #expect(model.step == .pushed)

            let occupied = FakePublishWorkspace()
            model = try await self.model([
                .init("", status: 422), .init(Self.repository()),
                .init(#"[{"name":"main","commit":{"sha":"abc"}}]"#)
            ], workspace: occupied)
            await model.publish(try #require(model.approve()))
            #expect(model.failure == .nameTaken)
            #expect(occupied.pushes.isEmpty)

            let exposed = FakePublishWorkspace()
            model = try await self.model(
                [.init("", status: 422), .init(Self.repository(visibility: "public"))], workspace: exposed
            )
            await model.publish(try #require(model.approve()))
            #expect(model.failure == .visibilityDiffers)
            #expect(exposed.added.isEmpty)
            #expect(exposed.pushes.isEmpty)
        }

        @Test func aLostResponseIsReconciledByReading() async throws {
            let workspace = FakePublishWorkspace()
            let model = try await model(
                [.init("", status: 502), .init(Self.repository()), .init("[]")], workspace: workspace
            )
            await model.publish(try #require(model.approve()))
            #expect(model.step == .pushed)
            #expect(posts.count == 1)

            let absent = FakePublishWorkspace()
            let other = try await self.model([.init("", status: 422), .init("", status: 404)], workspace: absent)
            await other.publish(try #require(other.approve()))
            #expect(other.failure == .github(.invalidInput))
            #expect(absent.pushes.isEmpty)
        }

        @Test func aCreationWithTheWrongVisibilityIsNeverPushed() async throws {
            let workspace = FakePublishWorkspace()
            let model = try await model([
                .init(Self.repository(visibility: "public"), status: 201),
                .init("", status: 422), .init("", status: 404)
            ], workspace: workspace)
            await model.publish(try #require(model.approve()))
            #expect(model.failure == .visibilityDiffers)
            #expect(model.step == .none)
            await model.publish(try #require(model.approve()))
            #expect(workspace.added.isEmpty)
            #expect(workspace.pushes.isEmpty)
        }

        @Test func theTrustQuestionComesForwardOverThePublishSheet() async throws {
            let model = try await model([], workspace: FakePublishWorkspace())
            let queue = IDEGitSheetQueue()
            let publish = IDEGitSheet.githubPublish(IDEGitHubPublishRequest(model: model))
            queue.present(publish)
            let question = IDEGitConfirmation(title: "Trust?", message: "", confirmTitle: "Trust", action: {})
            queue.present(.confirm(question))
            #expect(queue.current?.id == IDEGitSheet.confirm(question).id)
            queue.finish(IDEGitSheet.confirm(question).id)
            #expect(queue.current?.id == publish.id)
        }
    }
}
