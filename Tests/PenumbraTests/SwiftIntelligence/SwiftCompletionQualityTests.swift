import EditorIntelligence
import Foundation
import SwiftIntelligence
import XCTest

/// Ranks Swift member completion on the library sources, or on `SWIFT_QUALITY_ROOT`. `SWIFT_QUALITY=1 swift test --filter
/// SwiftCompletionQualityTests`. The expected name is the identifier the file already uses after a
/// dot; the provider sees only its first character, then ``DefaultRanker`` orders the list.
final class SwiftCompletionQualityTests: XCTestCase {
    func testSwiftQualityBaseline() async throws {
        guard ProcessInfo.processInfo.environment["SWIFT_QUALITY"] == "1" else {
            throw XCTSkip("Set SWIFT_QUALITY=1 to score Swift completion ranking")
        }
        let root = ProcessInfo.processInfo.environment["SWIFT_QUALITY_ROOT"].map { URL(fileURLWithPath: $0) }
            ?? URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Sources")
        let index = SwiftIndex()
        await index.setRoot(root)
        let provider = SwiftCompletionProvider(index: index)
        let files = swiftFiles(under: root)
        let sampled = strideSample(files, count: intEnv("SWIFT_QUALITY_FILES", 40))
        let perFile = intEnv("SWIFT_QUALITY_POSITIONS", 20)
        var sites = 0
        var empty = 0
        var absent = 0
        var recall1 = 0
        var recall3 = 0
        var recall8 = 0
        var reciprocal = 0.0
        var samples: [String] = []
        var misses: [String] = []
        for file in sampled {
            guard let text = try? String(contentsOf: file, encoding: .utf8),
                  (text as NSString).length < 200_000 else { continue }
            let found = memberSites(in: text, limit: perFile)
            for site in found {
                let prefix = String(site.name.prefix(1))
                let ns = text as NSString
                let caret = site.start + (prefix as NSString).length
                let tail = site.start + (site.name as NSString).length
                guard caret <= tail, tail <= ns.length else { continue }
                let buffer = ns.substring(to: caret) + ns.substring(from: tail)
                let end = CompletionCorpusRunner.position(in: buffer, utf16Offset: caret)
                let start = CompletionCorpusRunner.position(in: buffer, utf16Offset: site.start)
                let document = Document(
                    url: file,
                    displayName: file.lastPathComponent,
                    contentSnapshot: TextSnapshot(version: 1, text: buffer),
                    selection: Selection(range: TextRange(start: end, end: end)),
                    cursor: Cursor(position: end),
                    viewport: Viewport(x: 0, y: 0, width: 800, height: 600),
                    languageIdentifier: "swift"
                )
                let items = await provider.provide(context: CompletionContext(
                    document: document,
                    cursor: Cursor(position: end),
                    trigger: .keystroke(prefix),
                    prefix: prefix,
                    range: TextRange(start: start, end: end)
                ))
                let ranked = CompletionCorpusRunner.rank(items, prefix: prefix)
                let rank = ranked.firstIndex {
                    $0.label == site.name || $0.label.hasPrefix(site.name + "(")
                }.map { $0 + 1 }
                sites += 1
                if items.isEmpty { empty += 1 }
                if let rank {
                    if rank <= 1 { recall1 += 1 }
                    if rank <= 3 { recall3 += 1 }
                    if rank <= 8 { recall8 += 1 }
                    reciprocal += 1.0 / Double(rank)
                    if rank > 1, rank <= 8, samples.count < 8 {
                        let line = ns.substring(with: ns.lineRange(for: NSRange(location: site.start, length: 0)))
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        let ahead = ranked.prefix(rank - 1).map(\.label).joined(separator: ", ")
                        samples.append("rank \(rank) `\(site.name)` over [\(ahead)] in \(file.lastPathComponent): \(line.prefix(100))")
                    }
                } else {
                    absent += 1
                    if misses.count < 8 {
                        misses.append("\(file.lastPathComponent) `\(site.name)` top: \(ranked.prefix(5).map(\.label).joined(separator: ", "))")
                    }
                }
            }
        }
        let denominator = Double(sites)
        func percent(_ count: Int) -> String {
            guard sites > 0 else { return "0.0%" }
            return String(format: "%.1f%%", 100.0 * Double(count) / denominator)
        }
        let mrr = sites > 0 ? reciprocal / denominator : 0
        let summary = "swift quality files=\(sampled.count) sites=\(sites) R@1 \(percent(recall1)) R@3 \(percent(recall3)) R@8 \(percent(recall8)) MRR \(String(format: "%.3f", mrr)) empty=\(empty) absent=\(absent)"
        print(summary)
        for sample in samples { print("SWIFT-RANK \(sample)") }
        for miss in misses { print("SWIFT-MISS \(miss)") }
        XCTAssertGreaterThan(sites, 100, summary)
        XCTAssertGreaterThan(recall8, 0, summary)
    }

    private struct MemberSite {
        var name: String
        var start: Int
    }

    /// Identifiers written after a dot, outside comments and strings. The start is a UTF-16 offset.
    private func memberSites(in text: String, limit: Int) -> [MemberSite] {
        var sites: [MemberSite] = []
        let scalars = Array(text.unicodeScalars)
        var index = 0
        var utf16 = 0
        var lineComment = false
        var block = false
        var string: UnicodeScalar?
        var triple = false
        var escaped = false
        func startsIdentifier(_ scalar: UnicodeScalar) -> Bool {
            scalar.properties.isAlphabetic || scalar == "_"
        }
        func continuesIdentifier(_ scalar: UnicodeScalar) -> Bool {
            startsIdentifier(scalar) || ("0"..."9").contains(Character(scalar))
        }
        while index < scalars.count {
            let scalar = scalars[index]
            let width = scalar.utf16.count
            if lineComment {
                if scalar == "\n" { lineComment = false }
                utf16 += width
                index += 1
                continue
            }
            if block {
                if scalar == "*" , index + 1 < scalars.count, scalars[index + 1] == "/" {
                    block = false
                    utf16 += width + scalars[index + 1].utf16.count
                    index += 2
                    continue
                }
                utf16 += width
                index += 1
                continue
            }
            if triple {
                if scalar == "\"" , index + 2 < scalars.count, scalars[index + 1] == "\"", scalars[index + 2] == "\"" {
                    triple = false
                    utf16 += width + scalars[index + 1].utf16.count + scalars[index + 2].utf16.count
                    index += 3
                    continue
                }
                utf16 += width
                index += 1
                continue
            }
            if let quote = string {
                if escaped { escaped = false }
                else if scalar == "\\" { escaped = true }
                else if scalar == quote { string = nil }
                utf16 += width
                index += 1
                continue
            }
            if scalar == "/" , index + 1 < scalars.count {
                if scalars[index + 1] == "/" { lineComment = true; utf16 += width + scalars[index + 1].utf16.count; index += 2; continue }
                if scalars[index + 1] == "*" { block = true; utf16 += width + scalars[index + 1].utf16.count; index += 2; continue }
            }
            if scalar == "\"" , index + 2 < scalars.count, scalars[index + 1] == "\"", scalars[index + 2] == "\"" {
                triple = true
                utf16 += width + scalars[index + 1].utf16.count + scalars[index + 2].utf16.count
                index += 3
                continue
            }
            if scalar == "\"" || scalar == "'" {
                string = scalar
                utf16 += width
                index += 1
                continue
            }
            if scalar == ".", index + 1 < scalars.count, startsIdentifier(scalars[index + 1]) {
                var end = index + 1
                var nameUTF16 = 0
                while end < scalars.count, continuesIdentifier(scalars[end]) {
                    nameUTF16 += scalars[end].utf16.count
                    end += 1
                }
                let name = String(String.UnicodeScalarView(scalars[(index + 1)..<end]))
                if name.count > 1 {
                    sites.append(MemberSite(name: name, start: utf16 + width))
                    if sites.count >= limit { return sites }
                }
                utf16 += width + nameUTF16
                index = end
                continue
            }
            utf16 += width
            index += 1
        }
        return sites
    }

    private func swiftFiles(under root: URL) -> [URL] {
        var files: [URL] = []
        if let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) {
            for case let url as URL in enumerator where url.pathExtension == "swift" && !SwiftPaths.isSkipped(url) {
                files.append(url)
            }
        }
        files.sort { $0.path < $1.path }
        return files
    }

    private func strideSample(_ urls: [URL], count: Int) -> [URL] {
        guard urls.count > count, count > 0 else { return urls }
        let step = Double(urls.count) / Double(count)
        return (0..<count).map { urls[min(urls.count - 1, Int(Double($0) * step))] }
    }

    private func intEnv(_ name: String, _ fallback: Int) -> Int {
        ProcessInfo.processInfo.environment[name].flatMap(Int.init) ?? fallback
    }
}
