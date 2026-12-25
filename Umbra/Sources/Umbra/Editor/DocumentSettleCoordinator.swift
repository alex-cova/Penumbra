import EditorIntelligence
import Foundation
import Penumbra

/// One pause for everything a window does because typing stopped.
///
/// Semantic colours, gutter markers, the Structure tree, auto-import, the name index and run
/// availability each used to keep a timer and read the buffer on their own. A keystroke now
/// registers them here. They share one trailing delay (an immediate request, such as opening a
/// file, does not wait unless a pause is already pending), one copy of the text, and then run
/// visible work before the rest. A newer
/// keystroke cancels the pause and anything it already started. A request for text that did not
/// change (a caret move, new gutter markers) never cancels a settle that is running: it joins it, so
/// the work that settle still owes is not lost.
///
/// The text is the buffer's shared ``TextView/materializedText(priority:)``. Callers that parse
/// Java of that exact string share ``JavaParseMemo``; this type does not know about languages.
@MainActor
final class DocumentSettleCoordinator {
    /// The buffer as it was when the pause ended.
    struct Snapshot: Sendable {
        let text: String
        let generation: UInt64
        /// UTF-16 offset of the caret when the work started.
        let caretUTF16: Int
    }

    /// Visible work (colours, markers, the Structure tree) runs before everything else.
    enum Phase: Int, Comparable {
        case visible = 0
        case language = 1

        static func < (lhs: Phase, rhs: Phase) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    private struct Consumer {
        var phase: Phase
        var run: @MainActor (TextView, Snapshot) async -> Void
    }

    private struct Batch {
        var delay: Duration
        /// Registration order. Replacing an id keeps its place.
        var consumers: [(id: String, consumer: Consumer)] = []
    }

    /// A settle doing its work, and what it still has to do, for one version of one buffer.
    @MainActor
    private final class Run {
        let buffer: ObjectIdentifier
        let generation: UInt64
        var consumers: [(id: String, consumer: Consumer)]
        var task: Task<Void, Never>?

        init(textView: TextView, consumers: [(id: String, consumer: Consumer)]) {
            buffer = textView.stringViewObjectIdentifier
            generation = textView.contentGeneration
            self.consumers = consumers
        }

        func isCurrent(for textView: TextView) -> Bool {
            buffer == textView.stringViewObjectIdentifier && generation == textView.contentGeneration
        }

        /// The next work to do: visible before the rest, then in registration order.
        func takeNext() -> Consumer? {
            guard let phase = consumers.map(\.consumer.phase).min(),
                  let index = consumers.firstIndex(where: { $0.consumer.phase == phase }) else { return nil }
            return consumers.remove(at: index).consumer
        }
    }

    private var batches: [ObjectIdentifier: Batch] = [:]
    private var runs: [ObjectIdentifier: Run] = [:]
    private let timers: KeyedDebouncer<ObjectIdentifier>

    init(timer: DebounceTimer = .system) {
        timers = KeyedDebouncer(timer: timer)
    }
    /// Settles that captured the buffer text. A burst of keystrokes is one, after the pause.
    private(set) var snapshotCount = 0

    /// Whether a settle is waiting or running for this editor.
    func isPending(for textView: TextView) -> Bool {
        let key = ObjectIdentifier(textView)
        return timers.isPending(key) || runs[key] != nil
    }

    /// Register `work` for `textView`'s next settle. The same `id` replaces its previous work
    /// instead of running twice. `delay` is how long typing must stay quiet. `.zero` runs
    /// immediately when nothing is waiting; if a pause is already pending, this work joins it.
    func schedule(
        textView: TextView,
        id: String,
        phase: Phase,
        after delay: Duration,
        _ work: @escaping @MainActor (TextView, Snapshot) async -> Void
    ) {
        let key = ObjectIdentifier(textView)
        cancelStaleRun(key, textView: textView)
        // Replaced before it started: only the new work is wanted.
        runs[key]?.consumers.removeAll { $0.id == id }
        var batch = batches[key] ?? Batch(delay: delay)
        let consumer = Consumer(phase: phase, run: work)
        if let index = batch.consumers.firstIndex(where: { $0.id == id }) {
            batch.consumers[index] = (id, consumer)
        } else {
            batch.consumers.append((id, consumer))
        }
        // A pause-delay request restarts the wait. An immediate request starts a settle only
        // when nothing is waiting; if a pause is already pending it joins that pause and leaves
        // the timer alone, so a preference refresh cannot flush a caret move's rebuild early.
        let restart = delay > .zero || batches[key] == nil
        if restart {
            batch.delay = delay
        }
        batches[key] = batch
        guard restart else { return }
        timers.schedule(key, after: batch.delay) { [weak self, weak textView] in
            self?.fire(key, textView: textView)
        }
    }

    /// Drop one consumer. The pause is cancelled when it was the last one.
    func cancel(_ id: String, for textView: TextView) {
        let key = ObjectIdentifier(textView)
        runs[key]?.consumers.removeAll { $0.id == id }
        guard var batch = batches[key] else { return }
        batch.consumers.removeAll { $0.id == id }
        if batch.consumers.isEmpty {
            batches[key] = nil
            timers.cancel(key)
        } else {
            batches[key] = batch
        }
    }

    func cancelAll() {
        batches.removeAll()
        timers.cancelAll()
        for run in runs.values { run.task?.cancel() }
        runs.removeAll()
    }

    /// Stops a settle whose text is gone: an edit registers its own work again.
    private func cancelStaleRun(_ key: ObjectIdentifier, textView: TextView) {
        guard let run = runs[key], !run.isCurrent(for: textView) else { return }
        run.task?.cancel()
        runs[key] = nil
    }

    private func fire(_ key: ObjectIdentifier, textView: TextView?) {
        guard let batch = batches.removeValue(forKey: key), let textView else { return }
        cancelStaleRun(key, textView: textView)
        if let run = runs[key] {
            run.consumers += batch.consumers
            return
        }
        let run = Run(textView: textView, consumers: batch.consumers)
        runs[key] = run
        // Its own task, so that scheduling the next pause does not cancel it.
        run.task = Task {
            await perform(run, in: textView)
            if runs[key] === run { runs[key] = nil }
        }
    }

    private func perform(_ run: Run, in textView: TextView) async {
        guard let materialized = await textView.snapshotText() else { return }
        guard !Task.isCancelled, run.isCurrent(for: textView) else { return }
        snapshotCount += 1
        while !Task.isCancelled, run.isCurrent(for: textView), let consumer = run.takeNext() {
            let snapshot = Snapshot(
                text: materialized.text,
                generation: materialized.generation,
                caretUTF16: textView.selectedRange.location
            )
            await consumer.run(textView, snapshot)
        }
    }
}
