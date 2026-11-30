import Foundation
import Penumbra
import XCTest

/// Which script makes the 2 MB emoji fixture slow to open: each sample alone, ~2 MB, 12 per line.
@MainActor
final class LoadBreakdownProbes: XCTestCase {
    static let samples: [(String, String)] = [
        ("ascii", "plain ascii words"),
        ("familyZWJ", "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}"),
        ("flags", "\u{1F1EF}\u{1F1F5}\u{1F1FA}\u{1F1F8}"),
        ("combining", "e\u{0301} a\u{0308} o\u{0302}\u{0323} Z\u{0335}\u{0321}\u{0358}\u{0337}"),
        ("skinTone", "\u{1F44D}\u{1F3FD}"),
        ("arabic", "\u{0645}\u{0631}\u{062D}\u{0628}\u{0627} \u{0628}\u{0627}\u{0644}\u{0639}\u{0627}\u{0644}\u{0645}"),
        ("cjk", "\u{65E5}\u{672C}\u{8A9E}\u{306E}\u{30C6}\u{30AD}\u{30B9}\u{30C8} \u{D55C}\u{AD6D}\u{C5B4}"),
        ("zeroWidth", "zero\u{200B}width\u{200C}join\u{200D}non\u{FEFF}bom"),
        ("bmpOnlyNonASCII", "\u{00E9}\u{00E8}\u{00FC}\u{00F1}"),
        ("astralOnly", "\u{1F600}\u{1F601}\u{1F602}"),
    ]

    func testOpenTimeByScript() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("audit-load-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for (name, sample) in Self.samples {
            let line = Array(repeating: sample, count: 12).joined(separator: " ") + "\n"
            let count = max(1, (2 * 1024 * 1024) / line.utf8.count)
            let text = String(repeating: line, count: count)
            let url = directory.appendingPathComponent("\(name).txt")
            try text.write(to: url, atomically: false, encoding: .utf8)

            let loadStart = now()
            let document = try await WorkbenchDocument.load(contentsOf: url, language: nil, languageIdentifier: nil)
            let loadMs = milliseconds(since: loadStart)
            _ = document

            let stateStart = now()
            _ = TextViewState(text: text, theme: DefaultTheme())
            let stateMs = milliseconds(since: stateStart)
            probe("load.\(name)", String(format: "bytes=%d lines=%d WorkbenchDocument.load=%.1fms TextViewState(text:)=%.1fms",
                                         text.utf8.count, count, loadMs, stateMs))
        }
    }
}
