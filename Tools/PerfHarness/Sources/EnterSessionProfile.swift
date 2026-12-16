@preconcurrency import AppKit
import EditorIntelligence
import Foundation
@_spi(Benchmarks) import Penumbra
import PenumbraLanguages

/// `enter-session`: an Umbra-like editing session on a Java file, reporting `LineManager` handle
/// growth and Enter latency by caret position. Baseline and targets live in
/// docs/EDITOR_PERF_PLAN.md.
///
///   swift run -c release PerfHarness enter-session synthetic [--lines 120000] [--samples 15]
///   swift run -c release PerfHarness enter-session Path/To/Big.java
///   swift run -c release PerfHarness enter-session synthetic --enter-only --samples 2000  # for `sample`
///
/// The text view matches Umbra's defaults: line numbers, folding, minimap, method separators and
/// Metal on. Each Enter is timed as `insertText("\n")` plus `layoutIfNeeded()`, then undone with
/// Backspace so every position is measured on the same text.
@MainActor
enum EnterSessionProfile {
    static func themedJavaState(text: String, themeID: String) -> TextViewState {
        guard let palette = ThemeCatalog.all.first(where: { $0.id == themeID }) else {
            fatalError("Unknown benchmark theme \(themeID)")
        }
        let theme = PaletteTheme(palette: palette, postscriptName: nil)
        return TextViewState(text: text, theme: theme, language: TreeSitterLanguage.bundled(forIdentifier: "java") ?? .java)
    }

    static func run(pathOrSynthetic: String, lines: Int, samples: Int, holdSeconds: Double = 0, enterOnly: Bool = false, diagnostics: Int = 0, themeID: String? = nil) {
        let text = pathOrSynthetic == "synthetic" || pathOrSynthetic == "-"
            ? syntheticJava(lines: lines)
            : ((try? String(contentsOfFile: pathOrSynthetic, encoding: .utf8)) ?? syntheticJava(lines: lines))
        let file = pathOrSynthetic == "synthetic" || pathOrSynthetic == "-" ? "synthetic-\(lines)" : pathOrSynthetic
        let sizeBytes = UInt64(text.utf8.count)
        let (window, textView) = makeTextView(text: text, themeID: themeID)
        defer { window.close() }
        if diagnostics > 0 {
            // Evenly spread zero-length warnings: stresses the per-edit marker shift and
            // the emphasis re-sync without depending on any intelligence service.
            let length = (text as NSString).length
            let step = max(length / diagnostics, 1)
            textView.diagnostics = (0..<diagnostics).map { index in
                TextViewDiagnostic(
                    range: NSRange(location: min(index * step, length), length: 0),
                    severity: .warning, message: "perf", source: "perf")
            }
        }
        let lineCount = textView.lineHandleStatistics.lineCount
        let hintCount = Int(ProcessInfo.processInfo.environment["PENUMBRA_INLAY_HINTS"] ?? "") ?? 0
        // The column the hints sit at: 8 by default (after the previous glyph), 0 for chips at the line start.
        let hintColumn = Int(ProcessInfo.processInfo.environment["PENUMBRA_INLAY_COLUMN"] ?? "") ?? 8
        func updateHints(around row: Int) {
            guard hintCount > 0 else { return }
            let half = min(hintCount, 512) / 2
            let lower = max(0, row - half)
            let upper = min(lineCount, row + half)
            guard lower < upper else { return }
            textView.inlayHints = (lower..<upper).compactMap { line in
                guard let offset = textView.location(at: TextLocation(lineNumber: line, column: hintColumn)) else { return nil }
                return InlayHint(utf16Offset: offset, label: "count:")
            }
        }
        warn("=== enter-session \(file): \(lineCount) lines, metal=\(textView.isMetalRenderingActive) ===")

        func reportHandles(_ step: String) {
            let stats = textView.lineHandleStatistics
            let malloc = Measurement.mallocBytesInUse()
            warn(String(format: "  %-34@ live=%7d created=%7d malloc=%@", step as NSString, stats.liveHandles,
                        stats.handlesCreated, Measurement.formatBytes(malloc) as NSString))
            ResultLog.row("handles_\(step)", file: file, sizeBytes: sizeBytes, seconds: 0,
                          extra: "live=\(stats.liveHandles) created=\(stats.handlesCreated) lines=\(stats.lineCount) malloc=\(malloc)")
        }

        func measureEnter(_ label: String, row: Int) {
            _ = textView.goToLine(row, select: .end)
            updateHints(around: row)
            pump(textView)
            // Warm up once so the first sample doesn't carry one-off costs (atlas, caches).
            textView.insertText("\n")
            textView.deleteBackward()
            pump(textView)
            textView.resetLineHandleCounters()
            let metalBefore = textView.metalPerformanceStats
            var times: [Double] = []
            times.reserveCapacity(samples)
            // Each step in its own pool, as an app event would be: top-level code never drains
            // the outer pool, which otherwise shows up as ~16 MB of pool pages at 120k lines.
            for _ in 0 ..< samples {
                autoreleasepool {
                    let start = CFAbsoluteTimeGetCurrent()
                    textView.insertText("\n")
                    textView.layoutIfNeeded()
                    times.append(CFAbsoluteTimeGetCurrent() - start)
                }
                Measurement.pumpRunLoop(seconds: 0.003)
            }
            let visits = textView.lineHandleStatistics.shiftVisits / max(samples, 1)
            // Paint work per Enter: glyph extracts and decoration builds (lines below the caret
            // only move, so ideally neither grows with the viewport).
            let metalAfter = textView.metalPerformanceStats
            let extracts = ((metalAfter?.glyphExtractCount ?? 0) - (metalBefore?.glyphExtractCount ?? 0)) / max(samples, 1)
            let decorations = ((metalAfter?.decorationBuildCount ?? 0) - (metalBefore?.decorationBuildCount ?? 0)) / max(samples, 1)
            for _ in 0 ..< samples {
                autoreleasepool {
                    textView.deleteBackward()
                }
            }
            pump(textView)
            let median = Measurement.percentile(times, 0.5)
            let p90 = Measurement.percentile(times, 0.9)
            let live = textView.lineHandleStatistics.liveHandles
            warn(String(format: "  Enter %-28@ median=%7.3f ms  p90=%7.3f ms  shiftVisits/Enter=%d  live=%d  extracts/Enter=%d  decorations/Enter=%d",
                        label as NSString, median * 1000, p90 * 1000, visits, live, extracts, decorations))
            ResultLog.row("enter_\(label)", file: file, sizeBytes: sizeBytes, seconds: median,
                          extra: "samples=\(times.count) p95=\(String(format: "%.6f", Measurement.percentile(times, 0.95))) p90=\(String(format: "%.6f", p90)) shiftVisits=\(visits) live=\(live) extracts=\(extracts) decorations=\(decorations)")
        }

        // What copying the whole buffer costs after an edit. ⌘-hover used to pay it on the main
        // thread (the first one after typing); `JumpToDefinitionController` now builds the string
        // off it, so this is the price of any caller that still reads `textView.text`.
        do {
            var times: [Double] = []
            for _ in 0 ..< max(samples, 5) {
                autoreleasepool {
                    textView.insertText(" ")
                    let start = CFAbsoluteTimeGetCurrent()
                    let copy = textView.text
                    times.append(CFAbsoluteTimeGetCurrent() - start)
                    _ = copy.utf8.count
                }
                textView.deleteBackward()
            }
            let median = Measurement.percentile(times, 0.5)
            warn(String(format: "  text_copy after an edit: median=%7.3f ms", median * 1000))
            ResultLog.row("text_copy", file: file, sizeBytes: sizeBytes, seconds: median, extra: "")
        }

        let top = min(40, lineCount - 1)
        let middle = lineCount / 2
        let end = max(lineCount - 20, 0)
        reportHandles("open")
        measureEnter("fresh_top", row: top)
        measureEnter("fresh_middle", row: middle)
        // Only Enter in the middle of the file, e.g. with many samples under a profiler.
        if enterOnly {
            return
        }

        // Read the whole file a page at a time, then jump around and select occurrences.
        // Each page is timed as offset change + layout + display (editor, gutter, minimap).
        let page = max(textView.bounds.height, 1)
        var offsetY: CGFloat = 0
        var pageTimes: [Double] = []
        while offsetY < textView.contentSize.height {
            autoreleasepool {
                let start = CFAbsoluteTimeGetCurrent()
                textView.contentOffset = CGPoint(x: 0, y: offsetY)
                textView.layoutIfNeeded()
                textView.displayIfNeeded()
                pageTimes.append(CFAbsoluteTimeGetCurrent() - start)
            }
            Measurement.pumpRunLoop(seconds: 0.01)
            offsetY += page
        }
        let pageMedian = Measurement.percentile(pageTimes, 0.5)
        let pageP90 = Measurement.percentile(pageTimes, 0.9)
        warn(String(format: "  Scroll page (%d pages)              median=%7.3f ms  p90=%7.3f ms",
                    pageTimes.count, pageMedian * 1000, pageP90 * 1000))
        ResultLog.row("scroll_page", file: file, sizeBytes: sizeBytes, seconds: pageMedian,
                      extra: "p95=\(String(format: "%.6f", Measurement.percentile(pageTimes, 0.95))) p90=\(String(format: "%.6f", pageP90)) pages=\(pageTimes.count)")
        // Small steps from the middle of the file: a real scroll moves a few lines per frame, which is
        // when per-frame overlays (sticky lines) run most often.
        var stepTimes: [Double] = []
        let stepStart = textView.contentSize.height / 2
        textView.contentOffset = CGPoint(x: 0, y: stepStart)
        textView.inlayHints = []
        pump(textView)
        let beforeHints = Measurement.mallocBytesInUse()
        updateHints(around: lineCount / 2)
        pump(textView)
        let afterHints = Measurement.mallocBytesInUse()
        ResultLog.row("inlay_memory", file: file, sizeBytes: sizeBytes, seconds: 0,
                      extra: "hints=\(textView.inlayHints.count) before=\(beforeHints) after=\(afterHints)")
        for step in 0 ..< 400 {
            autoreleasepool {
                let start = CFAbsoluteTimeGetCurrent()
                textView.contentOffset = CGPoint(x: 0, y: stepStart + CGFloat(step) * 24)
                textView.layoutIfNeeded()
                textView.displayIfNeeded()
                stepTimes.append(CFAbsoluteTimeGetCurrent() - start)
            }
            Measurement.pumpRunLoop(seconds: 0.002)
        }
        let stepMedian = Measurement.percentile(stepTimes, 0.5)
        let stepP90 = Measurement.percentile(stepTimes, 0.9)
        warn(String(format: "  Scroll step (%d steps of 24 pt)     median=%7.3f ms  p90=%7.3f ms",
                    stepTimes.count, stepMedian * 1000, stepP90 * 1000))
        ResultLog.row("scroll_step", file: file, sizeBytes: sizeBytes, seconds: stepMedian,
                      extra: "p95=\(String(format: "%.6f", Measurement.percentile(stepTimes, 0.95))) p90=\(String(format: "%.6f", stepP90)) steps=\(stepTimes.count)")
        warn("  Sticky lines pinned after the last step: \(textView.stickyLineCountForBenchmarks)")
        reportHandles("scrolled_whole_file")
        for fraction in [0.1, 0.5, 0.9] {
            _ = textView.goToLine(Int(Double(lineCount) * fraction))
            pump(textView)
        }
        reportHandles("goto_jumps")
        let word = (textView.text as NSString).range(of: "total")
        if word.location != NSNotFound {
            textView.selectedRange = word
            // Selecting (plus the layout it triggers), then scrolling while every match is
            // selected: selection chrome is refreshed on each layout pass.
            let selectStart = CFAbsoluteTimeGetCurrent()
            autoreleasepool {
                textView.selectAllOccurrences()
                textView.layoutIfNeeded()
                textView.displayIfNeeded()
            }
            let selectTime = CFAbsoluteTimeGetCurrent() - selectStart
            let selectionCount = textView.selectedRanges.count
            pump(textView)
            var selectedPageTimes: [Double] = []
            for index in 0 ..< 40 {
                autoreleasepool {
                    let start = CFAbsoluteTimeGetCurrent()
                    textView.contentOffset = CGPoint(x: 0, y: CGFloat(index) * page)
                    textView.layoutIfNeeded()
                    textView.displayIfNeeded()
                    selectedPageTimes.append(CFAbsoluteTimeGetCurrent() - start)
                }
                Measurement.pumpRunLoop(seconds: 0.01)
            }
            let selectedPageMedian = Measurement.percentile(selectedPageTimes, 0.5)
            warn(String(format: "  Select All Occurrences (%d)          %7.3f ms  scroll page with them median=%7.3f ms",
                        selectionCount, selectTime * 1000, selectedPageMedian * 1000))
            ResultLog.row("select_all_occurrences", file: file, sizeBytes: sizeBytes, seconds: selectTime,
                          extra: "selections=\(selectionCount)")
            ResultLog.row("scroll_page_with_selections", file: file, sizeBytes: sizeBytes, seconds: selectedPageMedian,
                          extra: "p90=\(String(format: "%.6f", Measurement.percentile(selectedPageTimes, 0.9)))")
            textView.selectedRange = NSRange(location: 0, length: 0)
            pump(textView)
        }
        reportHandles("select_all_occurrences")
        // What the per-line caches cost: the memory-warning handlers drop line controllers (and
        // their typesetting) except for visible lines.
        NotificationCenter.default.post(name: Notification.Name("UIApplicationDidReceiveMemoryWarningNotification"), object: nil)
        pump(textView)
        reportHandles("after_memory_warning")

        measureEnter("walked_top", row: top)
        measureEnter("walked_middle", row: middle)
        measureEnter("walked_end", row: end)

        // Gutter line markers, as Umbra's Java gutter icons: one on every method and class line.
        // Enter must not pay per marker; replacing the set is what a background refresh does.
        let documentLines = (textView.text as String).components(separatedBy: "\n")
        var markers: [GutterLineMarker] = []
        for (index, line) in documentLines.enumerated() where line.contains("public ") {
            let icon: GutterLineMarkerIcon = line.contains("class ") ? .overridden : .implementing
            markers.append(GutterLineMarker(id: markers.count, line: index + 1, icon: icon, tooltip: "Implements Base.compute"))
        }
        var setTimes: [Double] = []
        for _ in 0 ..< samples {
            autoreleasepool {
                let start = CFAbsoluteTimeGetCurrent()
                textView.setLineMarkers(markers)
                textView.layoutIfNeeded()
                textView.displayIfNeeded()
                setTimes.append(CFAbsoluteTimeGetCurrent() - start)
                // Alternate so every sample replaces a different set.
                textView.setLineMarkers(Array(markers.dropLast()))
                textView.layoutIfNeeded()
            }
        }
        textView.setLineMarkers(markers)
        pump(textView)
        let setMedian = Measurement.percentile(setTimes, 0.5)
        warn(String(format: "  Set %d line markers               median=%7.3f ms", markers.count, setMedian * 1000))
        ResultLog.row("set_line_markers", file: file, sizeBytes: sizeBytes, seconds: setMedian, extra: "markers=\(markers.count)")
        measureEnter("markers_top", row: top)
        measureEnter("markers_middle", row: middle)
        if textView.lineMarkers.count != markers.count {
            warn("  WARNING: \(textView.lineMarkers.count) of \(markers.count) markers survived Enter/Backspace")
        }

        // F07: a multi-line paste while many handles are live. Every inserted line used to renumber
        // every live handle, so this cost lines x handles; it runs last because it makes the
        // document longer.
        do {
            let pasteLines = 5_000
            let pasted = String(repeating: "int pasted = 0;\n", count: pasteLines)
            _ = textView.goToLine(middle, select: .end)
            pump(textView)
            let before = textView.lineHandleStatistics
            textView.resetLineHandleCounters()
            let start = CFAbsoluteTimeGetCurrent()
            autoreleasepool {
                textView.insertText(pasted)
                textView.layoutIfNeeded()
            }
            let elapsed = CFAbsoluteTimeGetCurrent() - start
            let after = textView.lineHandleStatistics
            let added = after.lineCount - before.lineCount
            warn(String(format: "  Paste %d lines           %8.3f ms  shiftVisits=%d  live=%d  (lines +%d)",
                        pasteLines, elapsed * 1000, after.shiftVisits, before.liveHandles, added))
            ResultLog.row("paste_\(pasteLines)_lines", file: file, sizeBytes: sizeBytes, seconds: elapsed,
                          extra: "shiftVisits=\(after.shiftVisits) live=\(before.liveHandles) linesAdded=\(added)")
            pump(textView)
        }

        // Keep the process (and text view) alive for `heap <pid>` / `vmmap` inspection.
        if holdSeconds > 0 {
            warn("  holding for \(holdSeconds)s: pid \(ProcessInfo.processInfo.processIdentifier)")
            Measurement.pumpRunLoop(seconds: holdSeconds)
        }
    }

    private static func makeTextView(text: String, themeID: String?) -> (NSWindow, TextView) {
        let frame = CGRect(x: 0, y: 0, width: 1200, height: 900)
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        let textView = TextView(frame: frame)
        textView.showLineNumbers = true
        textView.isLineFoldingEnabled = true
        textView.showMinimap = true
        textView.showMethodSeparators = true
        // Umbra pins the enclosing class and method; PENUMBRA_NO_STICKY=1 measures without them.
        textView.showsStickyLines = ProcessInfo.processInfo.environment["PENUMBRA_NO_STICKY"] == nil
        // Umbra's Smart Keys default to on; PENUMBRA_NO_SMART_KEYS=1 measures Enter without them.
        textView.insertsClosingBraceOnEnter = ProcessInfo.processInfo.environment["PENUMBRA_NO_SMART_KEYS"] == nil
        // Umbra sets this; it selects the Java declaration rules (method separators).
        textView.languageIdentifier = "java"
        window.contentView = textView
        window.makeKeyAndOrderFront(nil)
        let state = themeID.map { themedJavaState(text: text, themeID: $0) }
            ?? TextViewState(text: text, language: TreeSitterLanguage.bundled(forIdentifier: "java") ?? .java)
        textView.setState(state)
        textView.layoutIfNeeded()
        Measurement.pumpRunLoop(seconds: 1.5)
        if ProcessInfo.processInfo.environment["PENUMBRA_CODE_VISION"] != nil {
            // A lens with a label above every method-looking line, as Umbra's code vision would.
            var lenses: [CodeVisionLens] = []
            (text as NSString).enumerateSubstrings(in: NSRange(location: 0, length: (text as NSString).length), options: .byLines) { line, range, _, _ in
                if let line, line.hasPrefix("    public ") || line.hasPrefix("    private ") || line.hasPrefix("    void ") {
                    lenses.append(CodeVisionLens(utf16Offset: range.location, entries: [CodeVisionEntry(id: "usages", text: "3 usages")]))
                }
            }
            // Umbra's providers stop at 400 lenses a file; PENUMBRA_CODE_VISION_LIMIT stresses past that.
            let limit = Int(ProcessInfo.processInfo.environment["PENUMBRA_CODE_VISION_LIMIT"] ?? "") ?? 400
            textView.codeVisionLenses = Array(lenses.prefix(limit))
            warn("  Code vision lenses: \(min(lenses.count, limit)) of \(lenses.count)")
        }
        if ProcessInfo.processInfo.environment["PENUMBRA_INLINE_GHOST"] != nil {
            // A multi-line ghost on the first line, as full-line completion would show:
            // layout then carries the first line's inline hint and the reserved room.
            let firstLineEnd = (text as NSString).range(of: "\n").location
            textView.inlineCompletion = InlineCompletionPresentation(
                utf16Offset: firstLineEnd == NSNotFound ? (text as NSString).length : firstLineEnd,
                text: "  ghost();\n    more();\n    evenMore();"
            )
            textView.layoutIfNeeded()
        }
        textView.layoutIfNeeded()
        return (window, textView)
    }

    private static func pump(_ textView: TextView) {
        autoreleasepool {
            textView.layoutIfNeeded()
            textView.displayIfNeeded()
        }
        Measurement.pumpRunLoop(seconds: 0.01)
    }

    /// Classes of eight small methods: realistic nesting and indentation for the Enter indenter.
    static func syntheticJava(lines target: Int) -> String {
        var out = ["package demo;", "", "import java.util.*;", ""]
        var classIndex = 0
        while out.count < target {
            out.append("public class Service\(classIndex) {")
            out.append("    private final Map<String, Integer> cache = new HashMap<>();")
            for method in 0 ..< 8 {
                out.append("")
                out.append("    /** Computes value \(method). */")
                out.append("    public int compute\(method)(String key, int limit) {")
                out.append("        int total = 0;")
                out.append("        for (int i = 0; i < limit; i++) {")
                out.append("            total += key.length() * i + \(method);")
                out.append("        }")
                out.append("        return cache.getOrDefault(key, total);")
                out.append("    }")
            }
            out.append("}")
            out.append("")
            classIndex += 1
        }
        return out.joined(separator: "\n")
    }

    private static func warn(_ message: String) {
        FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
    }
}
