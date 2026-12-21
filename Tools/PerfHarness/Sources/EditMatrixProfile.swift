@preconcurrency import AppKit
import EditorIntelligence
import Foundation
@_spi(Benchmarks) import Penumbra
import PenumbraLanguages

/// `edit-matrix`: one reproducible table of editing latencies per document size.
///
///   swift run -c release PerfHarness edit-matrix [--sizes 1000,10000,50000,120000] [--samples 200]
///                                                [--ops type,delete,indent,scroll,jump,structsel,highlight,present]
///                                                [--panes 1] [--pause-ms N]
///
/// A synthetic Java file (`EnterSessionProfile.syntheticJava`) is opened with Umbra's defaults
/// (line numbers, folding, minimap, method separators, Metal when available). Every row reports
/// p50/p95/p99/max in milliseconds over `--samples` repetitions, plus the main thread's CPU per
/// repetition, whole-buffer materializations (`pieceTreeMaterializeCount`) and, with Metal, glyph
/// extracts and decoration builds per repetition.
///
/// What each timing is:
///  - Every row except `present` and `highlight` is **CPU-only**: the edit or movement plus
///    `layoutIfNeeded()` (and `displayIfNeeded()` for scroll and jump rows), measured on the main
///    thread with the wall clock. It ends before the GPU has drawn anything.
///  - `present` is **input to present-commit**: from `insertText` until the Metal canvas bumps its
///    paint generation (a command buffer was committed). It does not include GPU execution or
///    display scan-out, so it is a lower bound on input-to-pixels.
///  - `highlight` is the `incrementalParse` stage the engine records for one typed character:
///    the synchronous `languageMode.textDidChange` call. Documents of 256 KiB and more are parsed
///    later and off the keystroke, so for them this is only the cost of scheduling; the time until
///    the highlight is repainted is not measured yet.
///
/// Each repetition is restored (untimed) so every sample starts from the same text. `--panes N`
/// opens N text views on the same text and mirrors the typed character into the others through
/// `TextView.applyMirroredEdit`, which is how Umbra keeps split panes of one document in step.
@MainActor
enum EditMatrixProfile {
    /// `--pause-ms N` replaces the idle gap between samples (default: each row's own, 2 to 10 ms). A
    /// shorter gap keeps the core busy and warm; a longer one lets it clock down, as between keystrokes.
    nonisolated(unsafe) static var pauseOverride: TimeInterval?

    static let allOps = ["type", "delete", "indent", "scroll", "jump", "structsel", "highlight", "present"]

    struct Probe {
        var times: [Double] = []
        var cpu = 0.0
        var materialize = 0
        var extracts = 0
        var decorations = 0
        var handled = 0
        var changed = 0
        var note = ""
    }

    static func run(arguments: [String]) {
        func value(_ flag: String) -> String? {
            guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
            return arguments[index + 1]
        }
        let sizes = (value("--sizes") ?? "1000,10000,50000,120000").split(separator: ",").compactMap { Int($0) }
        let samples = Int(value("--samples") ?? "") ?? 200
        let ops = (value("--ops")?.split(separator: ",").map(String.init)) ?? allOps
        let panes = max(1, Int(value("--panes") ?? "") ?? 1)
        pauseOverride = value("--pause-ms").flatMap { Double($0) }.map { $0 / 1000 }

        // Tracing stays off except inside `highlight`: with it on, `TextInputView.insertText` re-records
        // the running total of `syncHighlightLines` on every keystroke, which doubles per call and
        // traps with an arithmetic overflow after ~63 inserts (reset per sample below to stay clear).
        let info = ProcessInfo.processInfo
        warn("# edit-matrix host: \(info.processorCount) cores, \(info.physicalMemory / 1_073_741_824) GB, \(info.operatingSystemVersionString)")
        #if DEBUG
        warn("# WARNING: DEBUG build. Timings below are not meaningful; use `swift build -c release`.")
        #else
        warn("# build: release")
        #endif
        warn("# sizes=\(sizes) samples=\(samples) panes=\(panes) ops=\(ops)")
        for lines in sizes {
            runSize(lines: lines, samples: samples, ops: ops, panes: panes)
        }
    }

    // MARK: - One document size

    private static func runSize(lines: Int, samples: Int, ops: [String], panes: Int) {
        let text = EnterSessionProfile.syntheticJava(lines: lines)
        let sizeBytes = UInt64(text.utf8.count)
        let file = "synthetic-\(lines)"
        let openStart = CFAbsoluteTimeGetCurrent()
        var views: [(NSWindow, TextView)] = []
        for _ in 0 ..< panes {
            views.append(EnterSessionProfile.makeTextView(text: text, themeID: nil))
        }
        defer { for (window, _) in views { window.close() } }
        let tv = views[0].1
        let others = views.dropFirst().map(\.1)
        let openSeconds = CFAbsoluteTimeGetCurrent() - openStart
        let lineCount = tv.lineHandleStatistics.lineCount
        let rssOpen = Measurement.residentMemoryBytes()
        warn("=== edit-matrix \(file): \(lineCount) lines, \(Measurement.formatBytes(sizeBytes)), panes=\(panes), metal=\(tv.isMetalRenderingActive), open+settle=\(String(format: "%.2f", openSeconds)) s, rss=\(Measurement.formatBytes(rssOpen)) ===")
        ResultLog.row("matrix_open", file: file, sizeBytes: sizeBytes, seconds: openSeconds,
                      extra: "rss=\(rssOpen) malloc=\(Measurement.mallocBytesInUse()) lines=\(lineCount) panes=\(panes) metal=\(tv.isMetalRenderingActive)")

        let top = min(40, lineCount - 1)
        let middle = lineCount / 2
        let end = max(lineCount - 20, 0)
        let ns = text as NSString

        func go(_ row: Int) {
            for view in views { _ = view.1.goToLine(row, select: .end) }
            for view in views { pump(view.1) }
        }

        func emit(_ metric: String, _ p: Probe, extra: String = "") {
            guard !p.times.isEmpty else {
                warn(String(format: "  %-26@ skipped %@", metric as NSString, p.note as NSString))
                ResultLog.row("matrix_\(metric)", file: file, sizeBytes: sizeBytes, seconds: 0, extra: "skipped=\(p.note)")
                return
            }
            let n = p.times.count
            let p50 = Measurement.percentile(p.times, 0.5)
            let p95 = Measurement.percentile(p.times, 0.95)
            let p99 = Measurement.percentile(p.times, 0.99)
            let worst = p.times.max() ?? 0
            let cpuMs = p.cpu / Double(n) * 1000
            let tail = extra + (p.note.isEmpty ? "" : " \(p.note)")
            let suffix = tail.isEmpty ? "" : "  \(tail)"
            warn(String(format: "  %-26@ p50=%8.3f p95=%8.3f p99=%8.3f max=%8.3f ms  cpu=%7.3f ms  mat=%d extracts/op=%d decor/op=%d%@",
                        metric as NSString, p50 * 1000, p95 * 1000, p99 * 1000, worst * 1000, cpuMs, p.materialize,
                        p.extracts / n, p.decorations / n, suffix as NSString))
            ResultLog.row("matrix_\(metric)", file: file, sizeBytes: sizeBytes, seconds: p50,
                          extra: "n=\(n) p95=\(fmt(p95)) p99=\(fmt(p99)) max=\(fmt(worst)) cpu=\(fmt(p.cpu / Double(n))) materialize=\(p.materialize) extracts=\(p.extracts / n) decorations=\(p.decorations / n) \(tail)")
        }

        for op in ops {
            switch op {
            case "type":
                for (label, row) in [("start", top), ("middle", middle), ("end", end)] {
                    go(row)
                    let p = measure(tv, n: samples, body: { tv.insertText("x") }, restore: { tv.deleteBackward() })
                    emit("type_\(label)", p)
                }
                if panes > 1 {
                    go(middle)
                    var location = 0
                    let p = measure(tv, n: samples, setup: { location = tv.selectedRange.location },
                                    body: {
                        tv.insertText("x")
                        tv.layoutIfNeeded()
                        for other in others {
                            _ = other.applyMirroredEdit(NSRange(location: location, length: 0), replacementText: "x")
                            other.layoutIfNeeded()
                        }
                    }, restore: {
                        tv.deleteBackward()
                        for other in others {
                            _ = other.applyMirroredEdit(NSRange(location: location, length: 1), replacementText: "")
                            other.layoutIfNeeded()
                        }
                    })
                    emit("type_middle_panes\(panes)", p)
                }
            case "delete":
                go(middle)
                let p = measure(tv, n: samples, setup: { tv.insertText("x") }, body: { tv.deleteBackward() })
                emit("delete_middle", p)
            case "indent":
                for count in [1, 50] {
                    let row = max(0, min(middle, lineCount - count - 2))
                    go(row)
                    let startLocation = tv.location(at: TextLocation(lineNumber: row, column: 3)) ?? 0
                    let endLocation = tv.location(at: TextLocation(lineNumber: row + count - 1, column: 3)) ?? startLocation
                    let selection = NSRange(location: startLocation, length: count == 1 ? 0 : max(0, endLocation - startLocation))
                    let p = measure(tv, n: samples, setup: { tv.selectedRange = selection }, body: { tv.shiftRight() }, restore: { tv.shiftLeft() })
                    emit("indent_\(count)_lines", p)
                }
            case "scroll":
                tv.selectedRange = NSRange(location: 0, length: 0)
                pump(tv)
                let page = max(tv.bounds.height, 1)
                let startY = max(0, tv.contentSize.height / 2 - page * CGFloat(samples) / 2)
                var index = 0
                var p = measure(tv, n: samples, pause: 0.01, display: true, setup: {}, body: {
                    tv.contentOffset = CGPoint(x: 0, y: startY + CGFloat(index) * page)
                    index += 1
                })
                emit("scroll_page", p)
                index = 0
                p = measure(tv, n: samples, pause: 0.002, display: true, setup: {}, body: {
                    tv.contentOffset = CGPoint(x: 0, y: startY + CGFloat(index) * 24)
                    index += 1
                })
                emit("scroll_step24", p)
            case "jump":
                let fractions: [Double] = [0.95, 0.05, 0.5, 0.0, 0.8, 0.2]
                var index = 0
                let p = measure(tv, n: samples, pause: 0.01, display: true, setup: {}, body: {
                    let row = min(lineCount - 1, Int(Double(lineCount) * fractions[index % fractions.count]))
                    index += 1
                    _ = tv.goToLine(row, select: .beginning)
                })
                emit("jump_goto_line", p)
            case "structsel":
                structuralSelection(tv, text: ns, samples: samples, middle: middle, go: go, emit: emit)
            case "highlight":
                go(middle)
                var parse: [Double] = []
                let before = tv.pieceTreeMaterializeCountForBenchmarks
                EditorPerformanceTrace.shared.isEnabled = true
                defer { EditorPerformanceTrace.shared.isEnabled = false }
                for _ in 0 ..< samples {
                    autoreleasepool {
                        EditorPerformanceTrace.shared.reset()
                        let count = EditorPerformanceTrace.shared.samples(for: .incrementalParse).count
                        tv.insertText("x")
                        tv.layoutIfNeeded()
                        Measurement.pumpRunLoop(seconds: 0.08)
                        let all = EditorPerformanceTrace.shared.samples(for: .incrementalParse)
                        parse.append(count < all.count ? all[count...].reduce(0, +) : 0)
                        tv.deleteBackward()
                        tv.layoutIfNeeded()
                        Measurement.pumpRunLoop(seconds: 0.02)
                    }
                }
                var p = Probe()
                p.times = parse
                p.materialize = tv.pieceTreeMaterializeCountForBenchmarks - before
                emit("highlight_incremental_parse", p, extra: "(synchronous textDidChange stage only; the deferred viewport parse of piece-tree documents is not captured)")
            case "present":
                go(middle)
                guard tv.isMetalRenderingActive else {
                    var p = Probe()
                    p.note = "Metal inactive"
                    emit("present_commit_middle", p)
                    break
                }
                var timeouts = 0
                var p = Probe()
                autoreleasepool {
                    tv.insertText("w")
                    tv.deleteBackward()
                    pump(tv)
                }
                let before = tv.pieceTreeMaterializeCountForBenchmarks
                for _ in 0 ..< samples {
                    autoreleasepool {
                        let generation = tv.metalPaintGeneration
                        let start = CFAbsoluteTimeGetCurrent()
                        tv.insertText("x")
                        tv.layoutIfNeeded()
                        var committed = false
                        while CFAbsoluteTimeGetCurrent() - start < 0.1 {
                            if tv.metalPaintGeneration != generation { committed = true; break }
                            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.0005))
                        }
                        let elapsed = CFAbsoluteTimeGetCurrent() - start
                        if committed { p.times.append(elapsed) } else { timeouts += 1 }
                        tv.deleteBackward()
                        pump(tv)
                    }
                }
                p.materialize = tv.pieceTreeMaterializeCountForBenchmarks - before
                emit("present_commit_middle", p, extra: "timeouts=\(timeouts) (input to present-commit, not to scan-out)")
            default:
                warn("  unknown op \(op)")
            }
        }

        let stats = tv.lineHandleStatistics
        warn(String(format: "  end: rss=%@ malloc=%@ live handles=%d", Measurement.formatBytes(Measurement.residentMemoryBytes()),
                    Measurement.formatBytes(Measurement.mallocBytesInUse()), stats.liveHandles))
        ResultLog.row("matrix_memory_end", file: file, sizeBytes: sizeBytes, seconds: 0,
                      extra: "rss=\(Measurement.residentMemoryBytes()) malloc=\(Measurement.mallocBytesInUse()) live=\(stats.liveHandles) created=\(stats.handlesCreated)")
        if tv.text.utf16.count != ns.length {
            warn("  WARNING: the document no longer matches its original after the run (\(tv.text.utf16.count) vs \(ns.length) units)")
            ResultLog.row("matrix_restore_failed", file: file, sizeBytes: sizeBytes, seconds: 0, extra: "")
        }
    }

    // MARK: - Structural selection

    private static func structuralSelection(
        _ tv: TextView, text ns: NSString, samples: Int, middle: Int,
        go: (Int) -> Void, emit: (String, Probe, String) -> Void
    ) {
        go(middle)
        Measurement.pumpRunLoop(seconds: 1.0)
        let anchor = ns.range(of: "getOrDefault(key, total)", options: [], range: NSRange(location: ns.length / 2, length: ns.length - ns.length / 2))
        guard anchor.location != NSNotFound else {
            var p = Probe(); p.note = "no anchor"
            emit("structsel", p, ""); return
        }
        let caret = NSRange(location: anchor.location + 16, length: 0) // inside `key`
        let argument = NSRange(location: anchor.location + "getOrDefault(".utf16.count, length: 3) // `key`
        let expand = EditorActionID("expandSelection")
        let shrink = EditorActionID("shrinkSelection")
        let next = EditorActionID("selectNextSyntaxNode")
        let previous = EditorActionID("selectPreviousSyntaxNode")

        func row(_ metric: String, setup: @escaping () -> Void, action: @escaping () -> Bool, tracking from: NSRange) {
            var p = Probe()
            var handled = 0
            var changed = 0
            p = measure(tv, n: samples, pause: 0.002, setup: setup, body: {
                if action() { handled += 1 }
                if tv.selectedRange != from { changed += 1 }
            }, afterWarmUp: { handled = 0; changed = 0 })
            p.handled = handled
            p.changed = changed
            emit(metric, p, "handled=\(handled)/\(samples) changed=\(changed)/\(samples)")
        }
        row("structsel_expand3", setup: { tv.selectedRange = caret }, action: {
            var any = false
            for _ in 0 ..< 3 { any = tv.perform(expand) || any }
            return any
        }, tracking: caret)
        row("structsel_shrink", setup: {
            tv.selectedRange = caret
            for _ in 0 ..< 3 { tv.perform(expand) }
        }, action: { tv.perform(shrink) }, tracking: caret)
        row("structsel_next_sibling", setup: { tv.selectedRange = argument }, action: { tv.perform(next) }, tracking: argument)
        row("structsel_prev_sibling", setup: { tv.selectedRange = NSRange(location: argument.location + 5, length: 5) },
            action: { tv.perform(previous) }, tracking: NSRange(location: argument.location + 5, length: 5))
        tv.selectedRange = NSRange(location: 0, length: 0)
    }

    // MARK: - Primitives

    /// Times `body` plus `layoutIfNeeded()` (and `displayIfNeeded()` with `display`) `n` times.
    /// `setup` runs before each timed region and `restore` after it, both untimed and both followed
    /// by a layout pass so their cost does not leak into the next sample.
    private static func measure(
        _ tv: TextView, n: Int, pause: TimeInterval = 0.003, display: Bool = false,
        setup: () -> Void = {}, body: () -> Void, restore: () -> Void = {}, afterWarmUp: () -> Void = {}
    ) -> Probe {
        autoreleasepool {
            setup(); body(); tv.layoutIfNeeded(); restore(); tv.layoutIfNeeded()
        }
        Measurement.pumpRunLoop(seconds: 0.02)
        afterWarmUp()
        var p = Probe()
        p.times.reserveCapacity(n)
        let materializeBefore = tv.pieceTreeMaterializeCountForBenchmarks
        let metalBefore = tv.metalPerformanceStats
        for _ in 0 ..< n {
            autoreleasepool {
                setup()
                tv.layoutIfNeeded()
                let cpuStart = Measurement.threadCPUSeconds()
                let start = CFAbsoluteTimeGetCurrent()
                body()
                tv.layoutIfNeeded()
                if display { tv.displayIfNeeded() }
                p.times.append(CFAbsoluteTimeGetCurrent() - start)
                p.cpu += Measurement.threadCPUSeconds() - cpuStart
                restore()
                tv.layoutIfNeeded()
            }
            Measurement.pumpRunLoop(seconds: pauseOverride ?? pause)
        }
        p.materialize = tv.pieceTreeMaterializeCountForBenchmarks - materializeBefore
        if let before = metalBefore, let after = tv.metalPerformanceStats {
            p.extracts = after.glyphExtractCount - before.glyphExtractCount
            p.decorations = after.decorationBuildCount - before.decorationBuildCount
        }
        return p
    }

    private static func pump(_ tv: TextView) {
        autoreleasepool {
            tv.layoutIfNeeded()
            tv.displayIfNeeded()
        }
        Measurement.pumpRunLoop(seconds: 0.01)
    }

    private static func fmt(_ seconds: Double) -> String { String(format: "%.6f", seconds) }

    private static func warn(_ message: String) {
        FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
    }
}
