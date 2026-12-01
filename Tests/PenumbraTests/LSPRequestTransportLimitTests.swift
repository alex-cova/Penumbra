@testable import EditorIntelligenceLSP
import Foundation
import XCTest

/// Automatic requests share a cap so a busy server cannot pile up unbounded work; a request the
/// user asked for (rename, formatting) is outside that cap, so a backlog never refuses it.
final class LSPRequestTransportLimitTests: XCTestCase {
    private final class Sent: @unchecked Sendable {
        private let lock = NSLock()
        private var methods: [String] = []
        func record(_ data: Data) {
            let method = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["method"] as? String ?? ""
            lock.lock()
            methods.append(method)
            lock.unlock()
        }
        var all: [String] {
            lock.lock()
            defer { lock.unlock() }
            return methods
        }
    }

    func testAUserInitiatedRequestIsSentWhileAutomaticOnesFillTheLimit() async throws {
        let sent = Sent()
        let transport = LSPRequestTransport(write: { sent.record($0) }, onRefresh: nil)
        let limit = LSPRequestTransport.maximumLimitedRequests
        var waiting: [Task<Void, Never>] = []
        for _ in 0 ..< limit {
            waiting.append(Task { _ = try? await transport.request("textDocument/hover", params: ["x": 1], timeout: nil) })
        }
        let deadline = Date().addingTimeInterval(5)
        while sent.all.filter({ $0 == "textDocument/hover" }).count < limit, Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(sent.all.filter { $0 == "textDocument/hover" }.count, limit)

        do {
            _ = try await transport.request("textDocument/hover", params: ["x": 1], timeout: nil)
            XCTFail("an automatic request past the limit is refused")
        } catch {
            XCTAssertTrue("\(error)".contains("tooManyRequests"), "\(error)")
        }

        let rename = Task { _ = try? await transport.request("textDocument/rename", params: ["x": 1], timeout: nil, limited: false) }
        while !sent.all.contains("textDocument/rename"), Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(sent.all.contains("textDocument/rename"), "the user's request is sent despite the backlog")

        rename.cancel()
        waiting.forEach { $0.cancel() }
        await transport.close()
    }

    func testUserInitiatedMethodsAreTheOnesTheUserWaitsOn() {
        let methods = LanguageServerClient.userInitiatedMethods
        for method in ["textDocument/rename", "textDocument/formatting", "textDocument/rangeFormatting", "textDocument/references", "textDocument/codeAction"] {
            XCTAssertTrue(methods.contains(method), method)
        }
        for method in ["textDocument/completion", "textDocument/hover", "textDocument/semanticTokens/full", "textDocument/diagnostic"] {
            XCTAssertFalse(methods.contains(method), method)
        }
    }
}
