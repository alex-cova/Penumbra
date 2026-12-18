import Foundation

/// Undo for a multibuffer: what the user typed in each excerpt, kept by excerpt rather than by
/// character range, so it survives the text being laid out again (a live refresh of other
/// excerpts, a save, growing an excerpt). The editor's own undo stack cannot: it holds ranges of
/// a text that is replaced wholesale each time.
///
/// A step is the texts of the excerpts a pause in typing changed, before and after. Undoing it
/// puts the "before" texts back, but only while every excerpt it touches still has the "after"
/// text; if something else changed one (the file moved under it), the history is dropped rather
/// than applied to the wrong text.
struct IDEMultiBufferUndoHistory: Equatable {
    struct Step: Equatable {
        var before: [Int: String]
        var after: [Int: String]

        var ids: Set<Int> { Set(before.keys).union(after.keys) }
        var unitCount: Int {
            (before.values.reduce(0) { $0 + $1.utf16.count }) + (after.values.reduce(0) { $0 + $1.utf16.count })
        }
    }

    /// The most steps kept.
    static let maximumSteps = 200
    /// The most UTF-16 units kept across all steps, before and after texts together.
    static let maximumUnits = 4_000_000

    private(set) var undoSteps: [Step] = []
    private(set) var redoSteps: [Step] = []

    var canUndo: Bool { !undoSteps.isEmpty }
    var canRedo: Bool { !redoSteps.isEmpty }

    /// A new edit: it becomes the newest step and what was undone can no longer be redone.
    mutating func record(before: [Int: String], after: [Int: String]) {
        guard !before.isEmpty, before != after else { return }
        redoSteps.removeAll()
        undoSteps.append(Step(before: before, after: after))
        trim()
    }

    /// The step to undo, taken off the stack, if `current` (an excerpt's text now, by id) still
    /// matches what it left. Otherwise nothing is returned and the history is dropped.
    mutating func takeUndo(current: (Int) -> String?) -> Step? {
        guard let step = undoSteps.last else { return nil }
        guard Self.applies(step.after, current: current) else {
            clear()
            return nil
        }
        undoSteps.removeLast()
        redoSteps.append(step)
        return step
    }

    /// The step to redo, on the same terms (the excerpts must have the texts the step started from).
    mutating func takeRedo(current: (Int) -> String?) -> Step? {
        guard let step = redoSteps.last else { return nil }
        guard Self.applies(step.before, current: current) else {
            clear()
            return nil
        }
        redoSteps.removeLast()
        undoSteps.append(step)
        return step
    }

    /// An excerpt grew: its texts in every step grow the same way.
    mutating func remap(id: Int, _ transform: (String) -> String) {
        func remapped(_ steps: [Step]) -> [Step] {
            steps.map { step in
                var step = step
                if let text = step.before[id] { step.before[id] = transform(text) }
                if let text = step.after[id] { step.after[id] = transform(text) }
                return step
            }
        }
        undoSteps = remapped(undoSteps)
        redoSteps = remapped(redoSteps)
    }

    /// Excerpts that merged away or were re-read: the steps that touch them go.
    mutating func forget(ids: Set<Int>) {
        guard !ids.isEmpty else { return }
        undoSteps.removeAll { !$0.ids.isDisjoint(with: ids) }
        redoSteps.removeAll { !$0.ids.isDisjoint(with: ids) }
    }

    mutating func clear() {
        undoSteps.removeAll()
        redoSteps.removeAll()
    }

    private static func applies(_ texts: [Int: String], current: (Int) -> String?) -> Bool {
        texts.allSatisfy { current($0.key) == $0.value }
    }

    private mutating func trim() {
        if undoSteps.count > Self.maximumSteps {
            undoSteps.removeFirst(undoSteps.count - Self.maximumSteps)
        }
        var units = undoSteps.reduce(0) { $0 + $1.unitCount }
        while units > Self.maximumUnits, undoSteps.count > 1 {
            units -= undoSteps.removeFirst().unitCount
        }
    }
}
