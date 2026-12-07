import AppKit
import EditorIntelligence
import Foundation
import Penumbra

/// A split view with inlay hints and code vision, opened, used and closed again and again: how often the
/// provider is asked for two panes on one file, what stays on the heap, and whether the editors go away.
///
///     swift run -c release PerfHarness inlay-cycles synthetic --lines 20000 --cycles 50
@MainActor
enum InlayCyclesProfile {
    private final class Counter: InlayHintProviding, CodeVisionProviding, @unchecked Sendable {
        private let lock = NSLock()
        private var hints = 0
        private var lenses = 0
        var counts: (hints: Int, lenses: Int) { lock.withLock { (hints, lenses) } }

        func inlayHints(for document: Document, in range: EditorIntelligence.TextRange) async -> [EditorIntelligence.InlayHint] {
            lock.withLock { hints += 1 }
            return stride(from: range.start.utf16Offset, to: range.end.utf16Offset, by: 160).prefix(180).map {
                EditorIntelligence.InlayHint(utf16Offset: $0, label: "value:")
            }
        }

        func codeVisionAnchors(for document: Document) async -> [Int] {
            Array(stride(from: 0, to: document.contentSnapshot.utf16Length, by: 1_500).prefix(400))
        }

        func codeVision(for document: Document, anchors: [Int]) async -> [CodeVisionLens] {
            lock.withLock { lenses += 1 }
            return anchors.map { CodeVisionLens(utf16Offset: $0, entries: [CodeVisionEntry(id: "usages", text: "3 usages")]) }
        }
    }

    private struct Service: LanguageService {
        let name = "counter"
        let languageIdentifiers: Set<String> = ["java"]
        let providers: LanguageProviders
        var policy: LanguagePolicy { .none }
        var tier: LanguageServiceTier { .semantic }
        var lineMarkerDescriptors: [LineMarkerDescriptor] { [] }
    }

    private final class Pane {
        let window: NSWindow
        let textView: TextView
        var controller: EditorIntelligenceController?

        init(window: NSWindow, textView: TextView) {
            self.window = window
            self.textView = textView
        }
    }

    private struct Weak { weak var view: TextView? }

    static func run(lines: Int, cycles: Int) {
        let text = (0..<lines).map { "        int value\($0) = compute(\($0), \"name\");" }.joined(separator: "\n")
        let provider = Counter()
        let registry = LanguageServiceRegistry(services: [
            Service(providers: LanguageProviders(inlayHints: provider, codeVision: provider)),
        ])
        var heap: [Double] = []
        var views: [Weak] = []
        var shownInSecondPane = 0

        for cycle in 0..<cycles {
            autoreleasepool {
                let bench = EditorWorkbench()
                let document = WorkbenchDocument(displayName: "A.java", text: text, languageIdentifier: "java")
                bench.openDocument(document)
                let adapter = PenumbraWorkbenchEditorAdapter(workbench: bench)
                var panes: [Pane] = []
                for _ in 0..<2 {
                    let frame = CGRect(x: 0, y: 0, width: 600, height: 800)
                    let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
                    window.isReleasedWhenClosed = false
                    let textView = TextView(frame: frame)
                    textView.isMetalRenderingEnabled = true
                    textView.languageIdentifier = "java"
                    textView.text = text
                    window.contentView = textView
                    window.makeKeyAndOrderFront(nil)
                    adapter.bindNavigationHistory(to: textView, document: document)
                    textView.layoutIfNeeded()
                    let pane = Pane(window: window, textView: textView)
                    let controller = EditorIntelligenceController(
                        textView: textView, adapter: adapter,
                        completionEngine: CompletionEngine(providers: [], debounceInterval: 0),
                        hoverEngine: HoverEngine(providers: []),
                        diagnosticEngine: DiagnosticEngine(providers: []),
                        services: EditorIntelligenceServices(
                            inlayHintProvider: registry.inlayHints, codeVisionProvider: registry.codeVision
                        )
                    )
                    controller.inlayHintsEnabled = true
                    controller.codeVisionEnabled = true
                    // As Umbra does when it shows a document in a pane.
                    controller.refreshInlayHints(reusingSharedResults: true)
                    controller.refreshCodeVision(delay: 0.1, reusingSharedResults: true)
                    pane.controller = controller
                    panes.append(pane)
                    views.append(Weak(view: textView))
                    Measurement.pumpRunLoop(seconds: 0.5)
                }
                if panes[1].textView.inlayHints.isEmpty == false { shownInSecondPane += 1 }
                for pane in panes {
                    pane.textView.scrollRangeToVisible(NSRange(location: (text as NSString).length / 2, length: 0))
                    Measurement.pumpRunLoop(seconds: 0.5)
                }
                for pane in panes {
                    pane.controller = nil
                    pane.window.contentView = nil
                    pane.window.close()
                }
                panes.removeAll()
            }
            Measurement.pumpRunLoop(seconds: 0.3)
            heap.append(Double(Measurement.mallocBytesInUse()) / 1_048_576)
            if cycle % 10 == 9 {
                FileHandle.standardError.write("  cycle \(cycle + 1): heap \(String(format: "%.1f", heap[cycle])) MB\n".data(using: .utf8)!)
            }
        }

        let alive = views.filter { $0.view != nil }.count
        let half = heap.count / 2
        // The first cycles fill caches; growth is judged over the second half.
        let growth = heap.count > 1 ? (heap[heap.count - 1] - heap[half]) / Double(max(heap.count - 1 - half, 1)) : 0
        let counts = provider.counts
        print("inlay_cycles lines=\(lines) cycles=\(cycles) heap_first_mb=\(String(format: "%.1f", heap.first ?? 0)) heap_mid_mb=\(String(format: "%.1f", heap[half])) heap_last_mb=\(String(format: "%.1f", heap.last ?? 0)) growth_per_cycle_mb=\(String(format: "%.3f", growth))")
        print("inlay_cycles_split hint_requests=\(counts.hints) lens_requests=\(counts.lenses) second_pane_had_hints=\(shownInSecondPane)/\(cycles) editors_still_alive=\(alive)/\(views.count)")
    }
}
