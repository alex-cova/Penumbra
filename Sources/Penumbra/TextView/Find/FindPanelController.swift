import func EditorIntelligence.runDetached
import Foundation
@preconcurrency import AppKit

/// Drives the find/replace panel via ``FindSession``/``FindSearchScheduler``/``FindSearchEngine``
/// instead of `TextView.search(for:)`'s synchronous `SearchController` path — search-as-you-type
/// and document-change refreshes are debounced 200ms and run off the main actor, so typing in the
/// find field (or editing the document while the panel is open) no longer blocks on a
/// whole-document scan. See PERFORMANCE_AUDIT.md Phase 2 #5 / migration step 2.
///
/// Replace All uses ``FindSearchEngine/replaceAllMatches(options:in:replacement:)`` to build a
/// ``BatchReplaceSet`` (preserving delta undo) rather than ``FindSearchEngine/replaceAll``'s
/// whole-new-`String` result. Documents at or above
/// ``FindSearchEngine/offMainCharacterThreshold`` scan off the main actor.
@MainActor
final class FindPanelController {
    weak var target: FindPanelTarget?
    weak var emphasisManager: EmphasisManager?

    private(set) var isVisible = false
    let panelView = FindPanelBarView()

    private let session = FindSession()
    private let scheduler = FindSearchScheduler()
    private var wrapAround = true
    private var replaceAllTask: Task<Void, Never>?
    /// Set by Next and Previous: the next outcome is the answer to a key the user pressed.
    private var speaksNextOutcome = false

    init(target: FindPanelTarget) {
        self.target = target
        panelView.isHidden = true
        panelView.onFindTextChanged = { [weak self] text in
            self?.session.query = text
            self?.scheduleFind(reveal: true)
        }
        panelView.onPrevious = { [weak self] in self?.selectPreviousMatch() }
        panelView.onNext = { [weak self] in self?.selectNextMatch() }
        panelView.onReplace = { [weak self] in self?.replaceCurrentMatch() }
        panelView.onReplaceAll = { [weak self] in self?.replaceAllMatches() }
        panelView.onClose = { [weak self] in self?.hide() }
        panelView.onMatchCaseChanged = { [weak self] matchCase in
            self?.session.matchCase = matchCase
            self?.scheduleFind(reveal: true)
        }
        panelView.onWholeWordChanged = { [weak self] wholeWord in
            self?.session.wholeWord = wholeWord
            self?.scheduleFind(reveal: true)
        }
        panelView.onWrapAroundChanged = { [weak self] wrapAround in
            self?.wrapAround = wrapAround
        }
        panelView.onUsesRegularExpressionChanged = { [weak self] usesRegex in
            self?.session.useRegex = usesRegex
            self?.scheduleFind(reveal: true)
        }
        panelView.onModeChanged = { [weak self] _ in
            guard let self else {
                return
            }
            self.target?.findPanelWillShow(panelHeight: self.panelHeight)
        }
    }

    var panelHeight: CGFloat {
        panelView.intrinsicContentSize.height
    }

    func show(mode: FindPanelMode = .find, initialQuery: String? = nil) {
        guard let target else {
            return
        }
        panelView.setMode(mode)
        if !isVisible {
            isVisible = true
            panelView.isHidden = false
            target.findPanelWillShow(panelHeight: panelHeight)
        }
        let query = initialQuery ?? target.selectedTextForFind()
        // Triggers `onFindTextChanged`, which updates `session.query`; the explicit `immediate:
        // true` below skips the 200ms debounce so opening the panel doesn't read as unresponsive.
        panelView.focusFindField(selecting: query)
        scheduleFind(immediate: true, reveal: true)
    }

    func hide() {
        guard isVisible else {
            return
        }
        isVisible = false
        scheduler.cancel()
        replaceAllTask?.cancel()
        panelView.isHidden = true
        emphasisManager?.removeEmphases(for: EmphasisGroup.find)
        target?.findPanelWillHide(panelHeight: panelHeight)
        target?.findPanelTargetView.window?.makeFirstResponder(target?.findPanelTargetView)
    }

    /// Replace asked for while the panel shows Find opens the replace row instead of closing the panel.
    func toggle(mode: FindPanelMode = .find) {
        if isVisible, mode == .replace, panelView.mode != .replace {
            panelView.setMode(.replace)
            // The same report the panel's own disclosure button makes: the panel is taller now.
            panelView.onModeChanged?(.replace)
            panelView.focusFindField(selecting: nil)
        } else if isVisible {
            hide()
        } else {
            show(mode: mode)
        }
    }

    /// Steps to the next / previous match of the last query without needing the panel, for the
    /// ⌘G / ⇧⌘G shortcuts. With no query yet there is nothing to step through, so it opens the panel.
    func findNext() {
        step(forward: true)
    }

    func findPrevious() {
        step(forward: false)
    }

    /// Called on every document edit while the panel is visible. Debounced/off-main like typing in
    /// the find field — this used to run a synchronous full-document scan on every keystroke typed
    /// into the *editor* (not just the find field) whenever the panel was open.
    func refreshIfVisible() {
        guard isVisible, !session.query.isEmpty else {
            return
        }
        scheduleFind()
    }
}

private extension FindPanelController {
    private func scheduleFind(immediate: Bool = false, reveal: Bool = false) {
        guard let target else {
            return
        }
        guard !session.query.isEmpty else {
            scheduler.cancel()
            session.clearHighlights()
            panelView.matchLabelText = ""
            panelView.matchLabelNotice = nil
            panelView.hasMatches = false
            panelView.showsNoResults = false
            emphasisManager?.removeEmphases(for: EmphasisGroup.find)
            return
        }
        let source = target.findTextSource
        let anchorLocation = target.findSelection?.location ?? 0
        scheduler.scheduleRefresh(
            session: session,
            source: source,
            anchorLocation: anchorLocation,
            immediate: immediate,
            isCurrent: { [weak self] in self?.isVisible ?? false },
            apply: { [weak self] in self?.didUpdateSearchOutcome(reveal: reveal) }
        )
    }

    private func didUpdateSearchOutcome(reveal: Bool) {
        updateMatchLabel()
        if speaksNextOutcome {
            speaksNextOutcome = false
            // "3/12" beside the field is all that says which match Next stopped at.
            VoiceOverSpeech.say(panelView.matchLabelText.replacingOccurrences(of: "/", with: " of "), from: panelView)
        }
        updateFindEmphases()
        if let currentRange = session.currentRange {
            target?.setSelectedRange(currentRange)
            if reveal {
                target?.revealFindMatch(currentRange)
            }
        }
    }

    private func updateMatchLabel() {
        // A windowed regex result can leave long matches out: mark the count and say why.
        let notice = session.query.isEmpty ? nil : session.incompleteNotice
        panelView.matchLabelNotice = notice
        let mark = notice == nil ? "" : "?"
        guard session.matchCount > 0, let currentIndex = session.currentIndex else {
            panelView.matchLabelText = session.query.isEmpty ? "" : "0/0\(mark)"
            panelView.hasMatches = false
            // A search still scanning has no verdict yet; an invalid pattern or an empty result is one.
            panelView.showsNoResults = !session.query.isEmpty && session.isComplete
            if let message = session.errorMessage {
                panelView.matchLabelNotice = message
            }
            return
        }
        panelView.showsNoResults = false
        panelView.hasMatches = true
        panelView.matchLabelText = "\(currentIndex + 1)/\(session.matchCount)\(session.isComplete ? "" : "+")\(mark)"
    }

    private func updateFindEmphases() {
        guard let emphasisManager else {
            return
        }
        let activeColor = NSColor.systemYellow
        let currentRange = session.currentRange
        // `session.highlightRanges` is a capped window (FindSearchEngine.maxHighlightedMatches)
        // around the current match, not every match in the document — deliberate, so opening the
        // find panel on a huge file with millions of matches doesn't materialize/emphasize all of
        // them. See PERFORMANCE_AUDIT.md Phase 2 #5.
        let emphases = session.highlightRanges.map { range in
            Emphasis(range: range,
                     style: .standard,
                     flash: false,
                     inactive: range != currentRange,
                     selectInDocument: false)
        }
        emphasisManager.replaceEmphases(emphases, for: EmphasisGroup.find, color: activeColor)
    }

    /// Advances to the next/previous match with a cheap forward/backward scan
    /// (`FindSearchEngine.findNext`/`findPrevious`, O(distance to match) — not a full recount),
    /// so jumping between matches on a huge file stays fast. The match-count label and highlight
    /// window are refreshed separately, immediately but asynchronously (`scheduleFind(immediate:
    /// true)`), since recomputing those requires a full-document scan.
    private func selectNextMatch() {
        guard session.matchCount > 0 else {
            return
        }
        step(forward: true)
    }

    private func step(forward: Bool) {
        guard let target else {
            return
        }
        guard !session.query.isEmpty else {
            show()
            return
        }
        if forward {
            stepForward(in: target)
        } else {
            stepBackward(in: target)
        }
    }

    private func stepForward(in target: FindPanelTarget) {
        let source = target.findTextSource
        let options = session.searchOptions()
        // Anchor on the target's actual current selection, not `session.currentRange` — the
        // latter is only updated once the async refresh below completes, so a second Next/
        // Previous click arriving before that lands would otherwise re-anchor on a stale range
        // and fail to advance.
        let after = target.findSelection.map { $0.location + max($0.length, 1) } ?? 0
        let next = FindSearchEngine.findNext(options: options, in: source, after: after)
            ?? (wrapAround ? FindSearchEngine.findNext(options: options, in: source, after: 0) : nil)
        guard let next else {
            return
        }
        target.setSelectedRange(next)
        target.revealFindMatch(next)
        refreshAfterStep()
    }

    private func selectPreviousMatch() {
        guard session.matchCount > 0 else {
            return
        }
        step(forward: false)
    }

    private func stepBackward(in target: FindPanelTarget) {
        let source = target.findTextSource
        let options = session.searchOptions()
        let before = target.findSelection?.location ?? source.utf16Length
        let previous = FindSearchEngine.findPrevious(options: options, in: source, before: before)
            ?? (wrapAround ? FindSearchEngine.findPrevious(options: options, in: source, before: source.utf16Length + 1) : nil)
        guard let previous else {
            return
        }
        target.setSelectedRange(previous)
        target.revealFindMatch(previous)
        refreshAfterStep()
    }

    /// The match count and highlights only matter while the panel is showing.
    private func refreshAfterStep() {
        if isVisible {
            speaksNextOutcome = true
            scheduleFind(immediate: true)
        }
    }

    private func replaceCurrentMatch() {
        guard let target, let currentRange = session.currentRange else {
            return
        }
        let replacement: String
        do {
            replacement = try FindSearchEngine.replacementText(
                options: session.searchOptions(),
                in: target.findTextSource,
                matching: currentRange,
                replacement: panelView.replaceText
            )
        } catch {
            replacement = panelView.replaceText
        }
        target.replace(currentRange, withText: replacement)
        scheduleFind(immediate: true)
    }

    private func replaceAllMatches() {
        guard let target, !session.query.isEmpty else {
            return
        }
        let options = session.searchOptions()
        let replacement = panelView.replaceText
        let source = target.findTextSource
        if source.utf16Length < FindSearchEngine.offMainCharacterThreshold {
            applyReplaceAll(options: options, in: source, replacement: replacement, to: target)
            return
        }
        let bufferVersion = target.findBufferVersion
        scheduler.cancel()
        replaceAllTask?.cancel()
        let limits = FindSearchEngine.limits
        replaceAllTask = Task { @MainActor [weak self, weak target] in
            let matches: [FindReplaceMatch]
            do {
                matches = try await runDetached(priority: .userInitiated) {
                    try FindSearchEngine.withLimits(limits) {
                        try FindSearchEngine.replaceAllMatches(
                            options: options,
                            in: source,
                            replacement: replacement
                        )
                    }
                }
            } catch {
                return
            }
            // The batch ranges address the snapshot, which may predate an edit or a tab switch.
            guard !Task.isCancelled, let self, self.isVisible, let target,
                  target.findBufferVersion == bufferVersion else {
                return
            }
            self.applyReplaceAll(matches, to: target)
        }
    }

    private func applyReplaceAll(
        options: FindSearchOptions,
        in source: any FindTextSource,
        replacement: String,
        to target: FindPanelTarget
    ) {
        let matches: [FindReplaceMatch]
        do {
            matches = try FindSearchEngine.replaceAllMatches(
                options: options,
                in: source,
                replacement: replacement
            )
        } catch {
            return
        }
        applyReplaceAll(matches, to: target)
    }

    private func applyReplaceAll(_ matches: [FindReplaceMatch], to target: FindPanelTarget) {
        let batch = BatchReplaceSet(replacements: matches.map {
            BatchReplaceSet.Replacement(range: $0.range, text: $0.replacementText)
        })
        target.replaceText(in: batch)
        scheduleFind(immediate: true)
    }
}
