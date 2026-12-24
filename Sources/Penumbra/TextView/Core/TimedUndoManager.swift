import Foundation

/// A host's own undo and redo for a text view whose steps the text view cannot keep (see
/// ``TextView/undoOverride``).
public struct TextUndoOverride {
    public var undo: () -> Void
    public var redo: () -> Void
    public var canUndo: () -> Bool
    public var canRedo: () -> Bool

    public init(
        undo: @escaping () -> Void,
        redo: @escaping () -> Void,
        canUndo: @escaping () -> Bool,
        canRedo: @escaping () -> Bool
    ) {
        self.undo = undo
        self.redo = redo
        self.canUndo = canUndo
        self.canRedo = canRedo
    }
}

final class TimedUndoManager: UndoManager {
    /// Set by ``TextView/undoOverride``: undo, redo and whether they are possible come from here,
    /// whichever way they were asked for (⌘Z, the Edit menu, a key interpreter).
    var undoOverride: TextUndoOverride?

    /// High enough for a long session; `defaultMaxUndoBytes` is what bounds memory.
    static let defaultMaxUndoGroups = 10_000
    static let defaultMaxUndoBytes = 64 * 1024 * 1024

    private let endGroupingInterval: TimeInterval = 1
    private var endGroupingTimer: Timer?
    private var hasOpenGroup: Bool {
        groupingLevel > 0
    }

    /// Maximum number of closed top-level undo groups. Oldest groups are discarded past this.
    var maxUndoGroups: Int = TimedUndoManager.defaultMaxUndoGroups {
        didSet {
            levelsOfUndo = max(maxUndoGroups, 1)
            trimIfNeeded()
        }
    }

    /// Approximate cap on retained undo payload (UTF-16 units × 2). Oldest groups are dropped
    /// when the running total exceeds this.
    var maxUndoBytes: Int = TimedUndoManager.defaultMaxUndoBytes {
        didSet { trimIfNeeded() }
    }

    /// While an input method composes, a pause does not end the step: choosing a candidate takes longer than the
    /// typing timer allows, and undo must remove the whole composition, not go back to its unconverted text.
    var isComposing = false {
        didSet {
            if oldValue, !isComposing, hasOpenGroup, explicitStepDepth == 0 { scheduleTimer() }
        }
    }
    /// Tells one group from the next: changes each time a group opens.
    private(set) var groupNumber = 0
    private var explicitStepDepth = 0
    /// A step opened by ``beginHeldUndoStep()`` that stays open across events.
    private var isHoldingStep = false
    private var groupPayloadBytes: [Int] = []
    private var currentGroupBytes = 0
    private var totalPayloadBytes = 0

    override init() {
        super.init()
        groupsByEvent = false
        levelsOfUndo = TimedUndoManager.defaultMaxUndoGroups
    }

    /// Bytes the manager currently believes the undo stack retains (closed groups plus the open one).
    var retainedPayloadBytes: Int { totalPayloadBytes + currentGroupBytes }

    func notePayloadBytes(_ bytes: Int) {
        currentGroupBytes += max(0, bytes)
        trimIfNeeded()
    }

    override func removeAllActions() {
        cancelTimer()
        if isHoldingStep {
            isHoldingStep = false
            explicitStepDepth -= 1
        }
        groupPayloadBytes.removeAll(keepingCapacity: false)
        currentGroupBytes = 0
        totalPayloadBytes = 0
        super.removeAllActions()
    }

    /// Opens a group, or, when one is already open, joins it and restarts the idle timer: a step
    /// ends after `endGroupingInterval` without an edit, not a fixed interval after its first edit,
    /// so typing with short pauses stays one step (Zed and VS Code group the same way).
    override func beginUndoGrouping() {
        guard explicitStepDepth == 0 else { return }
        if !hasOpenGroup {
            openGroup()
        }
        scheduleTimer()
    }

    /// Closes a coalesced typing group if one is open, then opens a fresh group.
    /// Multi-caret and other batch edits must use this so `endUndoGrouping()` does not
    /// close the in-progress 1s typing group.
    func beginIsolatedUndoGrouping() {
        endUndoGrouping()
        beginUndoGrouping()
    }

    override func endUndoGrouping() {
        // Inside `performUndoStep` only the step's owner closes the group.
        guard explicitStepDepth == 0 else { return }
        closeGroup()
    }

    /// Runs `body` as exactly one undo step. Unlike the raw begin/end pair (which means "make sure a group is
    /// open" and "close the open group", and which about 80 call sites rely on), the step owns its group: the
    /// begin/end calls and the idle timer inside `body` cannot close it, so edits that isolate their own step
    /// when used alone (a multi-character delete, Replace All) join this one instead of splitting it. Steps nest;
    /// the outermost one closes the group. A typing group that is open when the step starts is closed first.
    @discardableResult
    func performUndoStep<T>(actionName: String? = nil, _ body: () throws -> T) rethrows -> T {
        if explicitStepDepth == 0 {
            closeGroup()
            openGroup()
        }
        explicitStepDepth += 1
        defer {
            explicitStepDepth -= 1
            if explicitStepDepth == 0 { closeGroup() }
        }
        let result = try body()
        if let actionName { setActionName(actionName) }
        return result
    }

    /// Opens one undo step that stays open across key events until ``endHeldUndoStep()``, so an
    /// edit made over several keys (a Vim insert or change, from its first key to Escape) undoes
    /// as one step. It works like ``performUndoStep(actionName:_:)`` spread over time: the typing
    /// timer and begin/end pairs inside it don't split it. Undo and redo end it first, so the
    /// history never stays locked. Opening a second held step while one is open does nothing.
    func beginHeldUndoStep() {
        guard !isHoldingStep else { return }
        if explicitStepDepth == 0 {
            closeGroup()
            openGroup()
        }
        explicitStepDepth += 1
        isHoldingStep = true
    }

    /// Whether a step from ``beginHeldUndoStep()`` is open.
    var isHoldingUndoStep: Bool { isHoldingStep }

    /// Closes the step ``beginHeldUndoStep()`` opened, if one is open.
    func endHeldUndoStep() {
        guard isHoldingStep else { return }
        isHoldingStep = false
        explicitStepDepth -= 1
        if explicitStepDepth == 0 { closeGroup() }
    }

    private func openGroup() {
        super.beginUndoGrouping()
        groupNumber += 1
    }

    private func closeGroup() {
        let wasOpen = hasOpenGroup
        cancelTimer()
        if hasOpenGroup {
            super.endUndoGrouping()
        }
        if wasOpen && !hasOpenGroup {
            groupPayloadBytes.append(currentGroupBytes)
            totalPayloadBytes += currentGroupBytes
            currentGroupBytes = 0
            trimIfNeeded()
        }
    }

    override var canUndo: Bool {
        undoOverride?.canUndo() ?? super.canUndo
    }

    override var canRedo: Bool {
        undoOverride?.canRedo() ?? super.canRedo
    }

    override func undo() {
        if let undoOverride {
            endHeldUndoStep()
            undoOverride.undo()
            return
        }
        endHeldUndoStep()
        guard explicitStepDepth == 0 else { return }
        endUndoGrouping()
        super.undo()
    }

    override func redo() {
        if let undoOverride {
            endHeldUndoStep()
            undoOverride.redo()
            return
        }
        endHeldUndoStep()
        guard explicitStepDepth == 0 else { return }
        endUndoGrouping()
        super.redo()
    }
}

private extension TimedUndoManager {
    private func trimIfNeeded() {
        let groupCap = max(maxUndoGroups, 1)
        if levelsOfUndo != groupCap {
            levelsOfUndo = groupCap
        }
        while groupPayloadBytes.count > groupCap {
            totalPayloadBytes -= groupPayloadBytes.removeFirst()
        }
        let byteCap = max(maxUndoBytes, 0)
        while totalPayloadBytes + currentGroupBytes > byteCap && !groupPayloadBytes.isEmpty {
            let remainingGroups = groupPayloadBytes.count - 1
            levelsOfUndo = max(remainingGroups, 1)
            totalPayloadBytes -= groupPayloadBytes.removeFirst()
            levelsOfUndo = groupCap
        }
        if totalPayloadBytes < 0 {
            totalPayloadBytes = 0
        }
    }

    private func scheduleTimer() {
        endGroupingTimer?.invalidate()
        let timer = Timer(timeInterval: endGroupingInterval, target: self, selector: #selector(timerDidTrigger), userInfo: nil, repeats: false)
        endGroupingTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func cancelTimer() {
        endGroupingTimer?.invalidate()
        endGroupingTimer = nil
    }

    @objc private func timerDidTrigger() {
        cancelTimer()
        guard !isComposing else { return }
        endUndoGrouping()
    }
}
