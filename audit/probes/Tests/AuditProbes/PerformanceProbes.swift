import AppKit
import Penumbra
import PenumbraLanguages
import QuartzCore
import XCTest

/// Open, first paint, typing and scrolling in a real window with Umbra's editor defaults
/// (line numbers, folding, minimap, method separators, sticky lines, Metal).
/// Run in release: `swift test -c release --filter PerformanceProbes`.
@MainActor
final class PerformanceProbes: XCTestCase {
    struct Case {
        let file: String
        let language: String?
    }

    static let cases: [Case] = [
        Case(file: "large_10mb.java", language: "java"),
        Case(file: "lines_100k.java", language: "java"),
        Case(file: "one_line_1mb.json", language: "json"),
        Case(file: "emoji_combining.txt", language: nil),
    ]

    private func commitFrame(_ window: NSWindow, _ textView: TextView) {
        textView.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        CATransaction.flush()
    }

    func testOpenTypeScroll() async throws {
        let only = ProcessInfo.processInfo.environment["AUDIT_CASE"]
        for item in Self.cases where only == nil || item.file == only {
            try await measure(item)
        }
    }

    private func measure(_ item: Case) async throws {
        let url = Fixtures.url(item.file)
        let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        let language = item.language.flatMap { BundledLanguages.language(forIdentifier: $0) }
        let footprintBefore = physicalFootprint()

        // Open → first frame
        let openStart = now()
        let document = try await WorkbenchDocument.load(contentsOf: url, language: language, languageIdentifier: item.language)
        let loadMs = milliseconds(since: openStart)
        let (window, textView) = makeWindowedTextView(umbraDefaults: true)
        defer { window.close() }
        let wrap = ProcessInfo.processInfo.environment["AUDIT_WRAP"] != "0"
        textView.isLineWrappingEnabled = wrap
        textView.languageIdentifier = item.language
        textView.setState(document.pendingState!)
        commitFrame(window, textView)
        let firstFrameMs = milliseconds(since: openStart)
        let footprintOpen = physicalFootprint()

        let parseStart = now()
        let deadline = Date().addingTimeInterval(60)
        while !textView.isSyntaxTreeReady, Date() < deadline { pump(0.005) }
        let parseMs = milliseconds(since: parseStart)
        pump(0.5)
        let footprintParsed = physicalFootprint()

        // Typing in the middle of the document (for the single-line file: the middle of the line).
        let length = textView.documentLength
        var location = length / 2
        if let textLocation = textView.textLocation(at: location) {
            _ = textView.goToLine(textLocation.lineNumber, select: .beginning)
        }
        textView.selectedRange = NSRange(location: location, length: 0)
        _ = textView.focusTextInput()
        commitFrame(window, textView)
        pump(0.2)
        for _ in 0..<5 {
            send(Keys.x, "x", to: textView)
            commitFrame(window, textView)
            pump(0.01)
        }
        var sync: [Double] = []
        var withTurn: [Double] = []
        for _ in 0..<120 {
            let start = now()
            send(Keys.x, "x", to: textView)
            commitFrame(window, textView)
            sync.append(milliseconds(since: start))
            RunLoop.current.run(mode: .default, before: Date())
            commitFrame(window, textView)
            withTurn.append(milliseconds(since: start))
            pump(0.03)
            location += 1
        }
        // Enter, which runs the indent logic and inserts a line.
        var enter: [Double] = []
        for _ in 0..<30 {
            let start = now()
            send(Keys.returnKey, "\r", to: textView)
            commitFrame(window, textView)
            enter.append(milliseconds(since: start))
            pump(0.03)
        }
        pump(1.0)
        let footprintTyped = physicalFootprint()

        // Scrolling: small steps from the top, then far jumps.
        textView.contentOffset = .zero
        commitFrame(window, textView)
        var smooth: [Double] = []
        for step in 1...240 {
            let start = now()
            textView.contentOffset = CGPoint(x: 0, y: CGFloat(step) * 30)
            commitFrame(window, textView)
            smooth.append(milliseconds(since: start))
        }
        var jumps: [Double] = []
        let maxOffset = max(textView.contentSize.height - textView.frame.height, 1)
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<40 {
            let start = now()
            textView.contentOffset = CGPoint(x: 0, y: CGFloat.random(in: 0...maxOffset, using: &generator))
            commitFrame(window, textView)
            jumps.append(milliseconds(since: start))
        }
        var horizontal: [Double] = []
        let maxX = max(textView.contentSize.width - textView.frame.width, 0)
        if maxX > 0 {
            textView.contentOffset = .zero
            for _ in 0..<40 {
                let start = now()
                textView.contentOffset = CGPoint(x: CGFloat.random(in: 0...maxX, using: &generator), y: 0)
                commitFrame(window, textView)
                horizontal.append(milliseconds(since: start))
            }
        }

        func mb(_ bytes: UInt64) -> String { String(format: "%.1fMB", Double(bytes) / 1_048_576) }
        if !horizontal.isEmpty {
            probe("perf.\(item.file).scroll.horizontalJump", Stats(samples: horizontal).summary)
        }
        probe("perf.\(item.file).config", "wrap=\(wrap) contentSize=\(textView.contentSize)")
        probe("perf.\(item.file).open", String(format: "size=%.1fMB load=%.1fms firstFrame=%.1fms fullParse=%.1fms treeReady=%@",
                                              Double(size) / 1_048_576, loadMs, firstFrameMs, parseMs, textView.isSyntaxTreeReady ? "true" : "false"))
        probe("perf.\(item.file).memory", "before=\(mb(footprintBefore)) afterOpen=\(mb(footprintOpen)) afterParse=\(mb(footprintParsed)) afterTyping=\(mb(footprintTyped)) delta=\(mb(footprintParsed &- footprintBefore))")
        probe("perf.\(item.file).typing.sync", Stats(samples: sync).summary)
        probe("perf.\(item.file).typing.withRunLoopTurn", Stats(samples: withTurn).summary)
        probe("perf.\(item.file).enter", Stats(samples: enter).summary)
        probe("perf.\(item.file).scroll.smooth", Stats(samples: smooth).summary)
        probe("perf.\(item.file).scroll.jump", Stats(samples: jumps).summary)
    }
}
