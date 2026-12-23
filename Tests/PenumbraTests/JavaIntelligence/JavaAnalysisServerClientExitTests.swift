import JavaIntelligence
import XCTest

/// Every request is answered when its server ends, whoever ended it. A shell script stands in for the
/// server, so these run without a JDK. A request that is not answered would hang, so each wait is bounded.
final class JavaAnalysisServerClientExitTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("analysis-exit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
    }

    /// A server that runs `onCheck` for a check and `onShutdown` for a shutdown. `$id` is the request's id.
    private func client(onCheck: String, onShutdown: String, idleTimeout: Duration = .seconds(600)) throws -> JavaAnalysisServerClient {
        let script = folder.appendingPathComponent("java")
        try """
        #!/bin/sh
        while IFS= read -r line; do
          id=$(printf '%s' "$line" | sed -E 's/.*"id":([0-9]+).*/\\1/')
          case "$line" in
            *'"method":"check"'*) \(onCheck) ;;
            *'"method":"shutdown"'*) \(onShutdown) ;;
          esac
        done
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return JavaAnalysisServerClient(
            configuration: JavaAnalysisServerConfiguration(jarURL: folder.appendingPathComponent("none.jar"), javaExecutable: script),
            idleTimeout: idleTimeout)
    }

    private static let answer = #"printf '{"id":%s,"result":{"diagnostics":[]}}\n' "$id""#

    private func begin(_ client: JavaAnalysisServerClient) async throws -> JavaAnalysisServerClient.CheckHandle {
        try await client.beginCheck(moduleId: "m", file: folder.appendingPathComponent("A.java"), text: "class A {}")
    }

    /// Runs `body` and fails the test instead of hanging when it does not return.
    private func bounded(_ what: String, _ body: @escaping @Sendable () async -> Void) async {
        let done = expectation(description: what)
        Task {
            await body()
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 20)
    }

    private static func assertTerminated(_ client: JavaAnalysisServerClient, _ handle: JavaAnalysisServerClient.CheckHandle) async {
        do {
            _ = try await client.result(for: handle)
            XCTFail("the server never answered")
        } catch JavaAnalysisServerError.terminated {
        } catch {
            XCTFail("expected terminated, got \(error)")
        }
    }

    func testACheckNobodyAwaitedYetFailsWhenTheServerDies() async throws {
        let client = try client(onCheck: "exit 3", onShutdown: "exit 0")
        let handle = try await begin(client)
        // The next request finds the dead server, so the first one is certainly over by then.
        let second = try await begin(client)
        await bounded("both checks") {
            await Self.assertTerminated(client, handle)
            await Self.assertTerminated(client, second)
        }
    }

    func testShutdownFailsAnUnansweredCheckAndReturns() async throws {
        let client = try client(onCheck: ":", onShutdown: "exit 0")
        let handle = try await begin(client)
        await bounded("the check and the shutdown") {
            async let waiting: Void = Self.assertTerminated(client, handle)
            await client.shutdown()
            await waiting
        }
    }

    func testAnswersWrittenJustBeforeTheExitAreStillDelivered() async throws {
        let client = try client(onCheck: "held=$id", onShutdown: "id=$held; \(Self.answer); exit 0")
        let handle = try await begin(client)
        await bounded("the drained check") {
            await client.shutdown()
            do {
                let diagnostics = try await client.result(for: handle)
                XCTAssertTrue(diagnostics.isEmpty)
            } catch {
                XCTFail("the answer was lost: \(error)")
            }
        }
    }

    func testTheClientWorksAgainAfterAnIdleShutdown() async throws {
        let client = try client(onCheck: Self.answer, onShutdown: "exit 0", idleTimeout: .milliseconds(50))
        let file = folder.appendingPathComponent("A.java")
        await bounded("checks around idle shutdowns") {
            for _ in 0 ..< 3 {
                do {
                    _ = try await client.check(moduleId: "m", file: file, text: "class A {}")
                } catch JavaAnalysisServerError.terminated {
                    // Sent to a server that was already going down: an answer, not a hang.
                } catch {
                    XCTFail("\(error)")
                }
                try? await Task.sleep(for: .milliseconds(150))
            }
        }
    }
}
