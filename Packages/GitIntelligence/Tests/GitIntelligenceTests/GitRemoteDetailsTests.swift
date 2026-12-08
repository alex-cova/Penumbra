import Foundation
import Testing

@testable import GitIntelligence

@Suite struct GitRemoteDetailsTests {
    @Test func addsARemoteWithoutRewritingOrReadingOptions() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let repository = try await GitRepository.initialize(at: directory)
        try await repository.addRemote(name: "origin", url: "https://example.test/a/b.git")
        await #expect(throws: (any Error).self) {
            try await repository.addRemote(name: "origin", url: "https://example.test/c/d.git")
        }
        await #expect(throws: (any Error).self) { try await repository.addRemote(name: "-f", url: "x") }
        await #expect(throws: (any Error).self) { try await repository.addRemote(name: "other", url: "--mirror=push") }
        #expect(try await repository.remoteDetailsResult().map(\.fetchURL) == ["https://example.test/a/b.git"])
    }

    @Test func tellsNoRemotesFromAFailedRead() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let repository = try await GitRepository.initialize(at: directory)
        #expect(try await repository.remoteDetailsResult().isEmpty)

        try Data("[broken".utf8).write(to: directory.appendingPathComponent(".git/config"))
        await #expect(throws: (any Error).self) { try await repository.remoteDetailsResult() }
        #expect(await repository.remoteDetails().isEmpty)
    }
}
