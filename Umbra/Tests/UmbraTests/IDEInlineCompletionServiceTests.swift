import AgentKitMLX
import EditorIntelligence
import Foundation
import XCTest
@testable import Umbra

final class IDEInlineCompletionServiceTests: XCTestCase {
    func testInstalledModelCompletesASyntheticSourceBuffer() async throws {
        guard let modelID = ProcessInfo.processInfo.environment["UMBRA_INLINE_MLX_MODEL"] else {
            throw XCTSkip("Set UMBRA_INLINE_MLX_MODEL to an already installed model to run local inference.")
        }
        let model = try XCTUnwrap(IDEInlineCompletionService.installedModels().first { $0.id == modelID })
        let previousRoots = LocalModelRuntime.extraMetalSearchRoots
        if let resources = Bundle(for: Self.self).resourceURL {
            LocalModelRuntime.extraMetalSearchRoots.append(resources)
        }
        defer { LocalModelRuntime.extraMetalSearchRoots = previousRoots }
        let service = IDEInlineCompletionService(model: model)
        let request = InlineCompletionRequest(
            filePath: "Addition.swift", languageID: "swift",
            prefix: "func add(_ a: Int, _ b: Int) -> Int {\n    return",
            suffix: "\n}", maxTokens: 32
        )

        var output = ""
        for try await delta in service.complete(request) {
            output += delta
        }
        XCTAssertFalse(output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        await service.runtime.unload()
    }
}
