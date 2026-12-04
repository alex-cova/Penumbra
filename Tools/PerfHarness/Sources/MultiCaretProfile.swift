@preconcurrency import AppKit
import Foundation
@_spi(Benchmarks) import Penumbra
import PenumbraLanguages

/// `multicaret`: edit latency with 1, 10, 100, 1,000 and 10,000 carets on a synthetic Java file.
///
///   swift run -c release PerfHarness multicaret synthetic [--lines 20000] [--samples 15] [--carets 1,10,100] [--ops type,backspace,enter,undo]
///
/// For each caret count and operation it reports p50/p95/p99/max in milliseconds over `--samples`
/// repetitions plus the malloc growth of the whole block. Each repetition is timed as the edit
/// plus `layoutIfNeeded()` (the main-thread work before the next frame), then restored so every
/// repetition starts from the same text:
///
///  - `type`     insertText("x") at every caret            (restored by deleteBackward, untimed)
///  - `backspace` deleteBackward() after a typed "x"        (restores itself)
///  - `enter`    insertText("\n") at every caret            (restored by undo, untimed)
///  - `undo`     undoManager.undo() of a typed "x"
///
/// The carets sit at column 4 of evenly spread lines, one per line. The text is compared with the
/// original after each block; a mismatch is reported on stderr and the row is flagged `restore=FAILED`.
@MainActor
enum MultiCaretProfile {
    static func run(lines: Int, samples: Int, caretCounts: [Int], operations: Set<String> = ["type", "backspace", "enter", "undo"]) {
        let text = EnterSessionProfile.syntheticJava(lines: lines)
        let frame = CGRect(x: 0, y: 0, width: 1200, height: 900)
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        let textView = TextView(frame: frame)
        textView.showLineNumbers = true
        textView.isLineFoldingEnabled = true
        textView.showMinimap = true
        textView.showMethodSeparators = true
        textView.isMetalRenderingEnabled = true
        textView.languageIdentifier = "java"
        window.contentView = textView
        window.makeKeyAndOrderFront(nil)
        textView.setState(TextViewState(text: text, language: TreeSitterLanguage.bundled(forIdentifier: "java") ?? .java))
        textView.layoutIfNeeded()
        Measurement.pumpRunLoop(seconds: 1.5)
        defer { window.close() }

        let lineCount = textView.lineHandleStatistics.lineCount
        let sizeBytes = UInt64(text.utf8.count)
        let file = "synthetic-\(lines)"
        warn("=== multicaret \(file): \(lineCount) lines, metal=\(textView.isMetalRenderingActive) ===")

        for count in caretCounts {
            guard count <= lineCount - 2 else {
                warn("  skipping \(count) carets: only \(lineCount) lines")
                continue
            }
            let carets = caretRanges(in: textView, count: count, lineCount: lineCount)
            guard carets.count == count else {
                warn("  could not place \(count) carets (placed \(carets.count))")
                continue
            }
            // Fewer samples for the largest counts so a run stays in the minutes.
            let n = count >= 10_000 ? max(3, samples / 3) : samples
            let mallocBefore = Measurement.mallocBytesInUse()
            var results: [String: [Double]] = [:]

            func place() {
                textView.selectedRanges = carets
                textView.layoutIfNeeded()
            }
            func timed(_ body: () -> Void) -> Double {
                let start = DispatchTime.now().uptimeNanoseconds
                body()
                textView.layoutIfNeeded()
                return Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
            }

            for _ in 0 ..< n {
                if operations.contains("type") {
                    place()
                    results["type", default: []].append(timed { textView.insertText("x") })
                    textView.deleteBackward()
                }
                if operations.contains("backspace") {
                    place()
                    textView.insertText("x")
                    results["backspace", default: []].append(timed { textView.deleteBackward() })
                }
                if operations.contains("enter") {
                    place()
                    results["enter", default: []].append(timed { textView.insertText("\n") })
                    textView.undoManager?.undo()
                }
                if operations.contains("undo") {
                    place()
                    textView.insertText("x")
                    results["undo", default: []].append(timed { textView.undoManager?.undo() })
                }
            }
            let restored = textView.text == text
            let mallocGrowth = Int64(Measurement.mallocBytesInUse()) - Int64(mallocBefore)
            if !restored { warn("  !! text differs from the original after \(count) carets") }

            for op in ["type", "backspace", "enter", "undo"] where operations.contains(op) {
                let values = results[op] ?? []
                let extra = String(
                    format: "carets=%d op=%@ n=%d p50_ms=%.3f p95_ms=%.3f p99_ms=%.3f max_ms=%.3f malloc_growth_bytes=%lld restore=%@",
                    count, op, values.count,
                    Measurement.percentile(values, 0.5), Measurement.percentile(values, 0.95),
                    Measurement.percentile(values, 0.99), values.max() ?? 0,
                    mallocGrowth, restored ? "ok" : "FAILED")
                ResultLog.row("multicaret_\(op)", file: file, sizeBytes: sizeBytes,
                              seconds: Measurement.percentile(values, 0.95) / 1000, extra: extra)
                warn("  " + extra)
            }
        }
    }

    /// One caret per line at column 4, spread evenly over the document (skipping the header lines).
    private static func caretRanges(in textView: TextView, count: Int, lineCount: Int) -> [NSRange] {
        let first = 4
        let usable = max(lineCount - first - 1, 1)
        let step = max(usable / count, 1)
        var ranges: [NSRange] = []
        ranges.reserveCapacity(count)
        for index in 0 ..< count {
            let line = first + index * step
            guard line < lineCount,
                  let offset = textView.location(at: TextLocation(lineNumber: line, column: 0)) else { break }
            ranges.append(NSRange(location: offset, length: 0))
        }
        return ranges
    }

    private static func warn(_ message: String) {
        FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
    }
}
