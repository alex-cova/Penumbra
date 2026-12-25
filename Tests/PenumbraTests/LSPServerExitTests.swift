@testable import EditorIntelligenceLSP
import Foundation
import JSONRPC
import XCTest

/// A server that exits while a request is on its way out. JSONRPC 0.9.2 answers such a request twice
/// (once when its input ends, once when the write fails), which traps and takes the app down with it.
/// Each request must fail exactly once, and never wait for an answer that cannot come.
final class LSPServerExitTests: XCTestCase {
    private struct BrokenPipe: Error {}

    func testAWriteThatFailsAfterTheServerExitedFailsTheRequestOnce() async throws {
        let (read, server) = AsyncStream<Data>.makeStream()
        let framed = DataChannel(
            writeHandler: { _ in
                server.finish()
                // Long enough for the end of the server's output to be handled first.
                try await Task.sleep(for: .milliseconds(100))
                throw BrokenPipe()
            },
            dataSequence: read
        )
        let session = JSONRPCSession(channel: LSPRequestTransport.connect(framed, onRefresh: nil).channel)
        await assertFails(session)
        // Past the late write error, which is what answered the request a second time.
        try await Task.sleep(for: .milliseconds(200))
        await assertFails(session)
    }

    /// The write starts in a task of its own, so the server can also exit after a request is queued
    /// and before its write begins. Which comes first is up to the scheduler, hence the rounds.
    func testAServerThatExitsAsTheRequestIsQueuedFailsItOnce() async {
        for _ in 0 ..< 2_000 {
            let (read, server) = AsyncStream<Data>.makeStream()
            let framed = DataChannel(writeHandler: { _ in }, dataSequence: read)
            let session = JSONRPCSession(channel: LSPRequestTransport.connect(framed, onRefresh: nil).channel)
            let exit = Task.detached { server.finish() }
            await assertFails(session)
            await exit.value
        }
    }

    func testAWriteErrorAloneFailsTheRequest() async {
        let (read, server) = AsyncStream<Data>.makeStream()
        defer { server.finish() }
        let framed = DataChannel(writeHandler: { _ in throw BrokenPipe() }, dataSequence: read)
        let session = JSONRPCSession(channel: LSPRequestTransport.connect(framed, onRefresh: nil).channel)
        await assertFails(session)
    }

    func testAnAnswerBeforeTheWriteFailsIsKept() async throws {
        let (read, server) = AsyncStream<Data>.makeStream()
        let framed = DataChannel(
            writeHandler: { _ in
                server.yield(Data(#"{"jsonrpc":"2.0","id":1,"result":"done"}"#.utf8))
                try await Task.sleep(for: .milliseconds(100))
                throw BrokenPipe()
            },
            dataSequence: read
        )
        let session = JSONRPCSession(channel: LSPRequestTransport.connect(framed, onRefresh: nil).channel)
        let answer: String = try await session.response(to: "shutdown")
        XCTAssertEqual(answer, "done")
        try await Task.sleep(for: .milliseconds(200))
        server.finish()
    }

    func testAClientWhoseServerExitsAtOnceAdvertisesNothingAndDoesNotHang() async {
        for _ in 0 ..< 200 {
            let (read, server) = AsyncStream<Data>.makeStream()
            let client = LanguageServerClient.make(
                write: { _ in },
                read: read,
                documentURI: { _ in "file:///tmp/A.swift" },
                workspaceRoot: URL(fileURLWithPath: "/tmp")
            )
            let exit = Task.detached { server.finish() }
            let features = await client.advertisedFeatures()
            XCTAssertTrue(features.isEmpty)
            await exit.value
        }
    }

    private func assertFails(_ session: JSONRPCSession, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            let _: String = try await session.response(to: "shutdown")
            XCTFail("the server never answered", file: file, line: line)
        } catch {}
    }
}
