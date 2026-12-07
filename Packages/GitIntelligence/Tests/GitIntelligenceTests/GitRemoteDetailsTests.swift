import Foundation
import Testing

@testable import GitIntelligence

@Suite struct GitRemoteDetailsTests {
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
