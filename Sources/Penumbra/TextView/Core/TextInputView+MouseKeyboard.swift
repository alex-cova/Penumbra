@preconcurrency import AppKit
import os
import Foundation

extension TextInputView {
    override func mouseDown(with event: NSEvent) {
        guard delegate?.textInputViewIsSelectable(self) ?? true else {
            super.mouseDown(with: event)
            return
        }
        // What is typed after a click is a step of its own.
        timedUndoManager.endUndoGrouping()
        forgetVerticalGoals()
        let point = convert(event.locationInWindow, from: nil)
        if !didRegisterTextDrag {
            registerForDraggedTypes([.string])
            didRegisterTextDrag = true
        }
        // `becomeFirstResponder()` alone does not install first-responder status in
        // AppKit — only `NSWindow.makeFirstResponder(_:)` does. Call it unconditionally
        // (for both editable and read-only) rather than only when already first responder.
        if window?.firstResponder !== self {
            window?.makeFirstResponder(self)
        }
        // ⌘-click on a linked part of an inlay hint follows the link instead of placing the caret.
        if event.modifierFlags.contains(.command), event.clickCount == 1,
           let (hint, part) = inlayHintPart(at: point), inlayHintPartClickHandler?(hint, part) == true {
            return
        }
        delegate?.textInputViewDidReceiveCaretRepositioningClick(self)
        if !(delegate?.textInputViewIsEditable(self) ?? true) {
            delegate?.textInputView(self, didRequestSelectionInteraction: true)
        }
        isMouseSelecting = true
        // Shift-click goes on by words or lines from a double or triple click whose selection is still there.
        let clickedGranularity = selection == selectionByUnits && !isMultiCursorActive ? dragGranularity : .character
        selectionByUnits = nil
        dragGranularity = .character
        pendingOptionClickPoint = nil
        pendingGutterClick = nil
        doubleShiftDetector.noteOtherInput()
        if let line = gutterLineForClick(at: point) {
            let isSecondary = event.modifierFlags.contains(.control)
            let click = GutterLineClick(line: line, isSecondary: isSecondary, event: event)
            if isSecondary {
                isMouseSelecting = false
                if gutterLineClickHandler?(click) == true { return }
                isMouseSelecting = true
            } else if event.clickCount == 1, !event.modifierFlags.contains(.shift) {
                // Decided on mouseUp: a drag turns it back into a line selection from here.
                pendingGutterClick = (point, click)
                return
            }
        }
        let isEditable = delegate?.textInputViewIsEditable(self) ?? true
        if event.modifierFlags.contains(.option), event.modifierFlags.contains(.shift), isEditable {
            // Option+Shift extends the active block selection (or starts one from the current
            // caret if none is active yet) — distinct from plain Shift, which is checked below
            // and extends a linear selection instead. Checked first since Shift alone would
            // otherwise win this modifier combination.
            beginBlockSelectionAtCurrentCaretIfNeeded()
            extendBlockSelection(to: point)
        } else if event.modifierFlags.contains(.shift), clickedGranularity.isUnit {
            dragGranularity = clickedGranularity
            extendDragSelection(to: point)
        } else if event.modifierFlags.contains(.shift) {
            collapseMultiSelectionToPrimary()
            // The end of the selection that stays, which typing and commands move without updating
            // `selectionAnchor`. Setting it first also records which end is the head.
            let anchor = selectionEnds?.anchor ?? 0
            selectionAnchor = anchor
            if let index = characterIndex(at: point) {
                setSelectedRange(from: anchor, to: index)
            }
        } else if event.modifierFlags.contains(.option), event.clickCount == 1, isEditable {
            // Deferred: a plain click (no drag before mouseUp) resolves into the existing
            // add-a-caret behavior; mouseDragged promotes it into a fresh block selection instead.
            pendingOptionClickPoint = point
        } else if event.clickCount >= 3 {
            selectParagraph(at: point)
            selectionAnchor = selection?.location
            if let selection { dragGranularity = .paragraph(selection) }
        } else if event.clickCount == 2 {
            selectWord(at: point)
            selectionAnchor = selection?.location
            if let selection { dragGranularity = .word(selection) }
        } else if event.clickCount == 1,
                  event.modifierFlags.intersection([.shift, .option, .command, .control]).isEmpty,
                  let selection, selection.length > 0,
                  let index = characterIndex(at: point),
                  NSLocationInRange(index, selection) {
            pendingTextDragOrigin = point
            isMouseSelecting = false
            return
        } else if let index = characterIndex(at: point) {
            selectionAnchor = index
            selection = NSRange(location: index, length: 0)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let origin = pendingTextDragOrigin {
            let distance = hypot(point.x - origin.x, point.y - origin.y)
            guard distance >= 4, let range = selection, range.length > 0,
                  let text = stringView.substring(in: range) else {
                return
            }
            pendingTextDragOrigin = nil
            isMouseSelecting = false
            beginTextDrag(of: text, range: range, with: event, at: point)
            return
        }
        guard isMouseSelecting, delegate?.textInputViewIsSelectable(self) ?? true else {
            super.mouseDragged(with: event)
            return
        }
        if let pending = pendingGutterClick {
            pendingGutterClick = nil
            if let index = characterIndex(at: pending.point) {
                selectionAnchor = index
                selection = NSRange(location: index, length: 0)
            }
        }
        if let pendingPoint = pendingOptionClickPoint {
            pendingOptionClickPoint = nil
            beginBlockSelection(at: pendingPoint)
            extendBlockSelection(to: point)
            return
        }
        extendDragSelection(to: point)
        updateDragAutoscroll(pointer: point)
    }

    /// Extends the block or linear selection being dragged to `point`.
    private func extendDragSelection(to point: CGPoint) {
        if blockSelectionController.isActive {
            extendBlockSelection(to: point)
            return
        }
        collapseMultiSelectionToPrimary()
        guard let index = characterIndex(at: point) else { return }
        switch dragGranularity {
        case .character:
            setSelectedRange(from: selectionAnchor ?? selection?.location ?? 0, to: index)
        case .word(let origin):
            extendDragSelection(from: origin, toUnit: wordRange(at: index), under: index)
        case .paragraph(let origin):
            extendDragSelection(from: origin, toUnit: paragraphRange(at: index), under: index)
        }
    }

    /// Extends a drag that began with a double or triple click from the word or paragraph it began on to the one
    /// under the pointer. The first one always stays selected, whichever side of it the pointer is on.
    private func extendDragSelection(from origin: NSRange, toUnit unit: NSRange?, under index: Int) {
        // Between words the pointer itself is the edge.
        let unit = unit.flatMap { index >= $0.location && index <= $0.upperBound ? $0 : nil } ?? NSRange(location: index, length: 0)
        let head: Int
        if index < origin.location {
            selectionAnchor = origin.upperBound
            head = min(unit.location, origin.location)
        } else {
            selectionAnchor = origin.location
            head = index <= origin.upperBound ? origin.upperBound : max(unit.upperBound, origin.upperBound)
        }
        setSelectedRange(from: selectionAnchor ?? origin.location, to: head)
    }

    /// The part of the viewport that shows text; the gutter covers the leading edge.
    private var dragVisibleRect: CGRect {
        let gutterWidth = min(gutterContainerView.isHidden ? 0 : gutterContainerView.frame.width, viewport.width)
        return CGRect(x: viewport.minX + gutterWidth, y: viewport.minY, width: viewport.width - gutterWidth, height: viewport.height)
    }

    /// Starts the autoscroll timer while the pointer is past an edge of the visible text, stops it otherwise.
    private func updateDragAutoscroll(pointer: CGPoint) {
        guard DragAutoscroll.delta(pointer: pointer, visibleRect: dragVisibleRect) != .zero else {
            stopDragAutoscroll()
            return
        }
        guard dragAutoscrollTimer == nil else { return }
        let timer = Timer(timeInterval: DragAutoscroll.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.dragAutoscrollTick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        dragAutoscrollTimer = timer
    }

    func stopDragAutoscroll() {
        dragAutoscrollTimer?.invalidate()
        dragAutoscrollTimer = nil
    }

    /// One autoscroll step: scroll, then extend the selection to what is now under the pointer.
    /// `pointer` reads the pointer in this view's coordinates (the window's mouse location by default).
    func dragAutoscrollTick(pointer: (() -> CGPoint)? = nil) {
        let readPointer = pointer ?? { [weak self] in
            guard let self, let window = self.window else { return .zero }
            return self.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        }
        guard isMouseSelecting, pointer != nil || window != nil else {
            stopDragAutoscroll()
            return
        }
        var point = readPointer()
        let delta = DragAutoscroll.delta(pointer: point, visibleRect: dragVisibleRect)
        guard delta != .zero else {
            stopDragAutoscroll()
            return
        }
        delegate?.textInputView(self, didRequestScrollBy: delta)
        point = readPointer()
        extendDragSelection(to: point)
    }

    override func mouseUp(with event: NSEvent) {
        isMouseSelecting = false
        stopDragAutoscroll()
        if pendingTextDragOrigin != nil {
            let point = convert(event.locationInWindow, from: nil)
            pendingTextDragOrigin = nil
            if let index = characterIndex(at: point) {
                selectionAnchor = index
                selection = NSRange(location: index, length: 0)
            }
        }
        if let pending = pendingGutterClick {
            pendingGutterClick = nil
            if gutterLineClickHandler?(pending.click) != true, let index = characterIndex(at: pending.point) {
                // Not handled: behave like the plain click it was.
                selectionAnchor = index
                selection = NSRange(location: index, length: 0)
            }
        }
        if let pendingPoint = pendingOptionClickPoint {
            pendingOptionClickPoint = nil
            if let index = characterIndex(at: pendingPoint) {
                toggleCaret(at: index)
            }
        }
        if selection?.length == 0 {
            selectionAnchor = selection?.location
        }
        selectionByUnits = dragGranularity.isUnit ? selection : nil
        super.mouseUp(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        guard delegate?.textInputViewIsSelectable(self) ?? true else {
            super.rightMouseDown(with: event)
            return
        }
        timedUndoManager.endUndoGrouping()
        let point = convert(event.locationInWindow, from: nil)
        if let line = gutterLineForClick(at: point),
           gutterLineClickHandler?(GutterLineClick(line: line, isSecondary: true, event: event)) == true {
            return
        }
        // Mirror `mouseDown`: take first responder for editable *and* read-only panes, and
        // switch a read-only pane's selection overlay on. Without this a right-click that
        // lands before any left-click leaves the overlay disabled, so "Select All" (and any
        // other selecting item) from the context menu updates the model range but never
        // paints a highlight.
        if window?.firstResponder !== self {
            window?.makeFirstResponder(self)
        }
        if !(delegate?.textInputViewIsEditable(self) ?? true) {
            delegate?.textInputView(self, didRequestSelectionInteraction: true)
        }
        if let index = characterIndex(at: point) {
            // The menu acts on what is selected when the click is on any of it.
            if !selectedRanges.contains(where: { $0.length > 0 && $0.location <= index && index <= $0.upperBound }) {
                selection = NSRange(location: index, length: 0)
            }
        }
        showContextMenu(with: event)
    }

    override func keyDown(with event: NSEvent) {
        // A hover preview belongs to the pointer: any key, Escape included, puts it away.
        dismissFoldPreview()
        // Not selectable at all (e.g. a plain label-like use) — behave exactly as before.
        guard delegate?.textInputViewIsSelectable(self) ?? true else {
            super.keyDown(with: event)
            return
        }
        // Read-only panes still get caret navigation, shift-selection and ⌘A/⌘C —
        // the same as a non-editable, selectable NSTextView — but no mutation.
        let isEditable = delegate?.textInputViewIsEditable(self) ?? true

        // While composing marked text, let the input context own every key.
        // Otherwise navigation/delete must be handled locally first:
        // NSTextInputContext.handleEvent returns true for those keys and then
        // calls doCommand(by:), which previously had no implementation — so
        // arrows and Backspace were swallowed while insertText still worked.
        if hasMarkedText(), inputContext?.handleEvent(event) == true {
            return
        }

        delegate?.textInputView(self, didReceiveKeyDown: event)
        // A key press cancels a half-formed double-modifier tap (e.g. ⇧ x ⇧).
        doubleShiftDetector.noteOtherInput()

        if delegate?.textInputView(self, shouldInterceptKeyDown: event) == true {
            return
        }

        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        // ⌘A stays hard-wired: it is the standard Select All and is intentionally matched
        // loosely (any ⌘ + "a"), unlike the exact-modifier keymap bindings.
        if flags.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "a" {
            selectAll(nil)
            return
        }

        // ⌘Z / ⌘⇧Z stay hard-wired for the same reason. The standard key-binding path
        // (`NSTextInputContext` → `doCommand(by:)`) does not reach this view's undo manager,
        // and a SwiftUI host's Edit menu consumes the shortcut for a different one.
        if performUndoOrRedo(for: event, flags: flags) {
            return
        }

        switch keymapDispatcher.resolve(event: event, keymap: keymap) {
        case .pendingChord:
            return
        case .action(let action):
            if performKeymapAction(action, isEditable: isEditable) {
                return
            }
            if delegate?.textInputView(self, didRequestAction: action) == true {
                return
            }
            // Neither core nor host handled it — try a built-in fallback, then swallow so the
            // key doesn't fall through to text insertion. A handler that returns `false` for "nothing
            // to do here" looks the same as no handler at all, so this reports it instead of beeping.
            if !performFallbackAction(action, isEditable: isEditable) {
                keymapLog.debug("key bound to \(String(describing: action), privacy: .public) was not handled and was swallowed")
                onUnhandledKeymapAction?(action)
            }
            return
        case .unhandled:
            break
        }

        // Sticky column-selection mode (⌘⇧8): arrows grow the rectangle, Esc is handled below.
        if blockSelectionController.isStickyModeEnabled {
            switch event.keyCode {
            case 0x7B:
                extendBlockSelection(in: .left)
                return
            case 0x7C:
                extendBlockSelection(in: .right)
                return
            case 0x7D:
                extendBlockSelection(in: .down)
                return
            case 0x7E:
                extendBlockSelection(in: .up)
                return
            default:
                break
            }
        }

        // ⌃⇧←/→/↑/↓ grow/shrink a block selection. Checked before the plain arrow-key switch
        // below, where ⇧ already means linear selection extension. Not expressed through the
        // keymap because it is a continuous directional gesture, not a discrete action.
        if flags == [.control, .shift] {
            switch event.keyCode {
            case 0x7B:
                extendBlockSelection(in: .left)
                return
            case 0x7C:
                extendBlockSelection(in: .right)
                return
            case 0x7D:
                extendBlockSelection(in: .down)
                return
            case 0x7E:
                extendBlockSelection(in: .up)
                return
            default:
                break
            }
        }

        switch event.keyCode {
        case 0x30 where isEditable && hasActiveSnippetSession:
            if flags.contains(.shift) {
                _ = retreatSnippetSession()
            } else {
                _ = advanceSnippetSession()
            }
            return
        case 0x7B:
            moveSelectionForArrowKey(direction: .left, flags: flags)
            return
        case 0x7C:
            moveSelectionForArrowKey(direction: .right, flags: flags)
            return
        case 0x7D:
            moveSelectionForArrowKey(direction: .down, flags: flags)
            return
        case 0x7E:
            moveSelectionForArrowKey(direction: .up, flags: flags)
            return
        case 0x73:
            moveSelectionsToLineBoundary(.backward, extending: flags.contains(.shift))
            return
        case 0x77:
            moveSelectionsToLineBoundary(.forward, extending: flags.contains(.shift))
            return
        case 0x33 where isEditable:
            if flags.contains(.option) {
                deleteWord(backward: true)
            } else {
                deleteBackward()
            }
            return
        case 0x75 where isEditable:
            if flags.contains(.option) {
                deleteWord(backward: false)
            } else {
                deleteForward()
            }
            return
        case 0x35:
            if blockSelectionController.isActive {
                endBlockSelection()
                collapseMultiSelectionToPrimary()
                return
            }
            if isMultiCursorActive {
                collapseMultiSelectionToPrimary()
                return
            }
            if hasActiveSnippetSession {
                cancelSnippetSession()
                return
            }
            if onUnhandledEscape?() == true {
                return
            }
        default:
            break
        }

        // Everything below mutates or inserts text — only while editable.
        guard isEditable else {
            super.keyDown(with: event)
            return
        }

        if inputContext?.handleEvent(event) == true {
            return
        }

        if event.characters == "\t", flags.isEmpty {
            doCommand(by: #selector(insertTab(_:)))
        } else if let characters = event.characters, !characters.isEmpty, shouldInsert(characters: characters, flags: flags) {
            insertText(characters)
        } else {
            super.keyDown(with: event)
        }
    }

    override func flagsChanged(with event: NSEvent) {
        if hoveredInlayPart != nil, !event.modifierFlags.contains(.command) { hoveredInlayPart = nil }
        onFlagsChanged?(event)
        if doubleShiftOpensQuickOpen, doubleShiftDetector.handleFlagsChanged(event) {
            if performKeymapAction(.quickOpenFile, isEditable: delegate?.textInputViewIsEditable(self) ?? true)
                || delegate?.textInputView(self, didRequestAction: .quickOpenFile) == true {
                return
            }
        }
        super.flagsChanged(with: event)
    }

    override func doCommand(by selector: Selector) {
        let isEditable = delegate?.textInputViewIsEditable(self) ?? true
        switch selector {
        case #selector(deleteBackward(_:)) where isEditable:
            deleteBackward()
        case #selector(deleteForward(_:)) where isEditable:
            deleteForward()
        case #selector(moveLeft(_:)):
            moveSelectionForArrowKey(direction: .left, flags: [])
        case #selector(moveRight(_:)):
            moveSelectionForArrowKey(direction: .right, flags: [])
        case #selector(moveUp(_:)):
            moveSelectionForArrowKey(direction: .up, flags: [])
        case #selector(moveDown(_:)):
            moveSelectionForArrowKey(direction: .down, flags: [])
        case #selector(moveLeftAndModifySelection(_:)):
            moveSelectionForArrowKey(direction: .left, flags: .shift)
        case #selector(moveRightAndModifySelection(_:)):
            moveSelectionForArrowKey(direction: .right, flags: .shift)
        // AppKit's default bindings send plain Page Up/Down as scrollPageUp:/scrollPageDown:; an editor moves
        // the caret with them, as it does for pageUp:/pageDown:.
        case #selector(pageDown(_:)), #selector(scrollPageDown(_:)):
            movePage(direction: .down, extending: false)
        case #selector(pageUp(_:)), #selector(scrollPageUp(_:)):
            movePage(direction: .up, extending: false)
        case #selector(pageDownAndModifySelection(_:)):
            movePage(direction: .down, extending: true)
        case #selector(pageUpAndModifySelection(_:)):
            movePage(direction: .up, extending: true)
        case #selector(moveUpAndModifySelection(_:)):
            moveSelectionForArrowKey(direction: .up, flags: .shift)
        case #selector(moveDownAndModifySelection(_:)):
            moveSelectionForArrowKey(direction: .down, flags: .shift)
        case #selector(moveWordLeft(_:)):
            moveSelectionForArrowKey(direction: .left, flags: .option)
        case #selector(moveWordRight(_:)):
            moveSelectionForArrowKey(direction: .right, flags: .option)
        case #selector(moveWordLeftAndModifySelection(_:)):
            moveSelectionForArrowKey(direction: .left, flags: [.option, .shift])
        case #selector(moveWordRightAndModifySelection(_:)):
            moveSelectionForArrowKey(direction: .right, flags: [.option, .shift])
        case #selector(moveToBeginningOfLine(_:)):
            moveSelectionToCaretStop(.line, direction: .backward, extending: false)
        case #selector(moveToEndOfLine(_:)):
            moveSelectionToCaretStop(.line, direction: .forward, extending: false)
        case #selector(moveToBeginningOfLineAndModifySelection(_:)):
            moveSelectionToCaretStop(.line, direction: .backward, extending: true)
        case #selector(moveToEndOfLineAndModifySelection(_:)):
            moveSelectionToCaretStop(.line, direction: .forward, extending: true)
        case #selector(moveForward(_:)):
            moveSelectionForArrowKey(direction: .right, flags: [])
        case #selector(moveBackward(_:)):
            moveSelectionForArrowKey(direction: .left, flags: [])
        case #selector(moveForwardAndModifySelection(_:)):
            moveSelectionForArrowKey(direction: .right, flags: .shift)
        case #selector(moveBackwardAndModifySelection(_:)):
            moveSelectionForArrowKey(direction: .left, flags: .shift)
        case #selector(moveToBeginningOfParagraph(_:)):
            moveSelections(to: .paragraph, direction: .backward, extending: false)
        case #selector(moveToEndOfParagraph(_:)):
            moveSelections(to: .paragraph, direction: .forward, extending: false)
        case #selector(moveToBeginningOfParagraphAndModifySelection(_:)):
            moveSelections(to: .paragraph, direction: .backward, extending: true)
        case #selector(moveToEndOfParagraphAndModifySelection(_:)):
            moveSelections(to: .paragraph, direction: .forward, extending: true)
        case #selector(deleteToEndOfParagraph(_:)) where isEditable:
            killToEndOfParagraph()
        case #selector(yank(_:)) where isEditable:
            yankKilledText()
        case #selector(transpose(_:)) where isEditable:
            transposeCharacters()
        case #selector(moveToBeginningOfDocument(_:)):
            moveSelectionToCaretStop(.document, direction: .backward, extending: false)
        case #selector(moveToEndOfDocument(_:)):
            moveSelectionToCaretStop(.document, direction: .forward, extending: false)
        case #selector(moveToBeginningOfDocumentAndModifySelection(_:)):
            moveSelectionToCaretStop(.document, direction: .backward, extending: true)
        case #selector(moveToEndOfDocumentAndModifySelection(_:)):
            moveSelectionToCaretStop(.document, direction: .forward, extending: true)
        case #selector(insertNewline(_:)) where isEditable, #selector(insertNewlineIgnoringFieldEditor(_:)) where isEditable:
            insertText("\n")
        case #selector(insertTab(_:)) where isEditable:
            if advanceSnippetSession() {
                break
            }
            if selectionSpansSeveralLines {
                shiftRight()
                break
            }
            insertTab()
        case #selector(insertBacktab(_:)) where isEditable:
            if retreatSnippetSession() {
                break
            }
            shiftLeft()
        case #selector(cancelOperation(_:)):
            if hasActiveSnippetSession {
                cancelSnippetSession()
                break
            }
            if onUnhandledEscape?() == true {
                break
            }
            super.doCommand(by: selector)
        case #selector(TextInputView.undoFromResponderChain(_:)):
            undoManager?.undo()
        case #selector(TextInputView.redoFromResponderChain(_:)):
            undoManager?.redo()
        default:
            super.doCommand(by: selector)
        }
    }

    /// ⌘Z undoes and ⌘⇧Z redoes. Option and Control are left alone so they can still be
    /// bound to other actions. The shortcut is consumed either way, so a closed stack does
    /// not insert "z".
    private func performUndoOrRedo(for event: NSEvent, flags: NSEvent.ModifierFlags) -> Bool {
        guard flags.contains(.command),
              !flags.contains(.option),
              !flags.contains(.control),
              event.charactersIgnoringModifiers?.lowercased() == "z" else {
            return false
        }
        if flags.contains(.shift) {
            undoManager?.redo()
        } else {
            undoManager?.undo()
        }
        return true
    }

    /// `undo:` / `redo:` are what Edit menus send down the responder chain. AppKit no longer
    /// declares them on `NSResponder`, so the text view has to provide them itself.
    @objc(undo:)
    func undoFromResponderChain(_ sender: Any?) {
        undoManager?.undo()
    }

    @objc(redo:)
    func redoFromResponderChain(_ sender: Any?) {
        undoManager?.redo()
    }
}

extension TextInputView {
    private func setSelectedRange(from anchor: Int, to index: Int) {
        let start = min(anchor, index)
        let end = max(anchor, index)
        selection = NSRange(location: start, length: end - start)
    }

    private func selectWord(at point: CGPoint) {
        if let index = characterIndex(at: point), let range = wordRange(at: index) {
            selection = range
        }
    }

    private func selectParagraph(at point: CGPoint) {
        if let index = characterIndex(at: point), let range = paragraphRange(at: index) {
            selection = range
        }
    }

    private func wordRange(at index: Int) -> NSRange? {
        WordSelection.unit(touching: index, in: stringView)
    }

    private func paragraphRange(at index: Int) -> NSRange? {
        range(of: .paragraph, at: index)
    }

    private func range(of granularity: EditorTextGranularity, at index: Int) -> NSRange? {
        let position = IndexedPosition(index: index)
        let start = tokenizer.position(from: position, toBoundary: granularity, inDirection: .backward) ?? position
        let end = tokenizer.position(from: position, toBoundary: granularity, inDirection: .forward) ?? position
        guard let start = (start as? IndexedPosition)?.index, let end = (end as? IndexedPosition)?.index, end >= start else {
            return nil
        }
        return NSRange(location: start, length: end - start)
    }

    /// Performs a keymap action the editor core owns. Returns `false` for actions that need a
    /// host (palette, LSP navigation, formatting) so the delegate gets a chance at them.
    func performKeymapAction(_ action: EditorActionID, isEditable: Bool) -> Bool {
        switch action {
        case .selectLines:
            selectLines()
        case .selectNextOccurrence:
            selectNextOccurrence()
        case .selectPreviousOccurrence:
            selectPreviousOccurrence()
        case .splitSelectionIntoLines:
            splitSelectionIntoLines()
        case .selectAllOccurrences:
            selectAllOccurrences()
        case .skipCurrentOccurrence:
            skipCurrentOccurrence()
        case .addCaretsToLineEnds:
            addCaretsToLineEnds()
        case .addCaretsToLineStarts:
            addSelectionsOnEachLine()
        case .addCaretAbove:
            addCaretAbove()
        case .addCaretBelow:
            addCaretBelow()
        case .undoLastCaretChange:
            undoLastCaretChange()
        case .unselectLastOccurrence:
            unselectLastOccurrence()
        case .goToMatchingBracket:
            goToMatchingBracket()
        case .nextMethod:
            return goToMethod(forward: true)
        case .previousMethod:
            return goToMethod(forward: false)
        case .moveToCodeBlockStart:
            return moveToCodeBlock(end: false, extendingSelection: false)
        case .moveToCodeBlockEnd:
            return moveToCodeBlock(end: true, extendingSelection: false)
        case .selectToCodeBlockStart:
            return moveToCodeBlock(end: false, extendingSelection: true)
        case .selectToCodeBlockEnd:
            return moveToCodeBlock(end: true, extendingSelection: true)
        case .selectNextSyntaxNode:
            selectSyntaxSibling(forward: true)
        case .selectPreviousSyntaxNode:
            selectSyntaxSibling(forward: false)
        case .expandSelection:
            expandSemanticSelection()
        case .shrinkSelection:
            shrinkSemanticSelection()
        case .toggleColumnSelectionMode:
            toggleColumnSelectionMode()
        case .toggleFindPanel:
            delegate?.textInputViewDidRequestToggleFindPanel(self, mode: .find)
        case .toggleReplacePanel:
            delegate?.textInputViewDidRequestToggleFindPanel(self, mode: .replace)
        case .findNext:
            delegate?.textInputView(self, didRequestFindStepForward: true)
        case .findPrevious:
            delegate?.textInputView(self, didRequestFindStepForward: false)
        case .duplicateLines:
            guard isEditable else { return true }
            duplicateSelectedLines()
        case .deleteLines:
            guard isEditable else { return true }
            deleteSelectedLines()
        case .moveLineUp:
            guard isEditable else { return true }
            moveSelectedLinesUp()
        case .moveLineDown:
            guard isEditable else { return true }
            moveSelectedLinesDown()
        case .moveStatementUp:
            guard isEditable else { return true }
            moveSelectedStatements(byOffset: -1)
        case .moveStatementDown:
            guard isEditable else { return true }
            moveSelectedStatements(byOffset: 1)
        case .joinLines:
            guard isEditable else { return true }
            joinSelectedLines()
        case .indentLines:
            guard isEditable else { return true }
            shiftRight()
        case .outdentLines:
            guard isEditable else { return true }
            shiftLeft()
        case .toggleComment:
            guard isEditable else { return true }
            toggleComment()
        case .toggleBlockComment:
            guard isEditable else { return true }
            toggleBlockComment()
        case .insertLineAbove:
            guard isEditable else { return true }
            insertLine(above: true)
        case .insertLineBelow:
            guard isEditable else { return true }
            insertLine(above: false)
        case .startNewLine:
            guard isEditable else { return true }
            startNewLine()
        case .completeStatement:
            guard isEditable else { return true }
            completeStatement()
        case .sortLinesAscending:
            guard isEditable else { return true }
            sortSelectedLines(descending: false)
        case .sortLinesDescending:
            guard isEditable else { return true }
            sortSelectedLines(descending: true)
        case .selectInsidePair:
            selectInsidePair()
        case .unwrapSelection:
            guard isEditable else { return true }
            unwrapSelection()
        case .reverseLines:
            guard isEditable else { return true }
            reverseSelectedLines()
        case .toggleCase:
            guard isEditable else { return true }
            toggleCase()
        case .collapseRegion:
            performCollapseRegion()
        case .expandRegion:
            performExpandRegion()
        case .collapseAllRegions:
            performCollapseAllRegions()
        case .expandAllRegions:
            performExpandAllRegions()
        case .collapseRegionRecursively:
            performCollapseRegionRecursively()
        case .expandRegionRecursively:
            performExpandRegionRecursively()
        default:
            // Not a core action (palette, navigation, formatting, surround-with…).
            return false
        }
        return true
    }

    /// Built-in fallbacks for actions no host handled — currently a local reindent when there
    /// is no LSP formatter.
    func performFallbackAction(_ action: EditorActionID, isEditable: Bool) -> Bool {
        guard isEditable else { return false }
        switch action {
        case .reformatCode:
            reindentSelectedLines()
            return true
        default:
            return false
        }
    }

    /// Home/End: every caret when there are several, otherwise the one selection.
    private func moveSelectionsToLineBoundary(_ direction: EditorTextDirection, extending: Bool) {
        moveSelections(to: .line, direction: direction, extending: extending)
    }

    func moveSelections(to stop: CaretStop, direction: EditorTextDirection, extending: Bool) {
        timedUndoManager.endUndoGrouping()
        forgetVerticalGoals()
        guard isMultiCursorActive else {
            moveSelectionToCaretStop(stop, direction: direction, extending: extending)
            return
        }
        if extending {
            extendAllSelections { caretStopLocation(stop, from: $0, direction: direction) }
        } else {
            moveAllSelections(to: { caretStopLocation(stop, from: $0, direction: direction) }, direction: direction)
        }
    }

    /// Plain ←/→ through an inlay hint: the caret first stops in front of the hint's chip, then after
    /// it, at one offset. Returns `true` when the key was that second (or first) stop and nothing else
    /// should move.
    private func stepOverInlayHint(direction: EditorTextLayoutDirection) -> Bool {
        guard direction == .left || direction == .right,
              hasInlayHints, !isMultiCursorActive,
              let selection, selection.length == 0 else {
            return false
        }
        let hasHint = inlayHintWidth(atLocation: selection.location) > 0
        if direction == .right, caretIsBeforeInlayHint {
            setInlayCaretAffinity(beforeHint: false)
            return true
        }
        if direction == .left, hasHint, !caretIsBeforeInlayHint {
            setInlayCaretAffinity(beforeHint: true)
            return true
        }
        return false
    }

    private func setInlayCaretAffinity(beforeHint: Bool) {
        guard caretIsBeforeInlayHint != beforeHint else { return }
        caretIsBeforeInlayHint = beforeHint
        inlayCaretAffinityDidChange()
        // The chip is not text, so VoiceOver would never say it: say it when the caret stops in front of it.
        if beforeHint, let location = selection?.location { announceInlayHint(atCaret: location) }
    }

    private func moveSelectionForArrowKey(direction: EditorTextLayoutDirection, flags: NSEvent.ModifierFlags) {
        timedUndoManager.endUndoGrouping()
        if flags.isEmpty, stepOverInlayHint(direction: direction) {
            return
        }
        defer {
            // Arriving from the left at a hint: the caret is in front of the chip first.
            if flags.isEmpty, direction == .right, !isMultiCursorActive, let selection, selection.length == 0,
               inlayHintWidth(atLocation: selection.location) > 0 {
                setInlayCaretAffinity(beforeHint: true)
            }
        }
        let textDirection = layoutDirectionToTextDirection(direction)
        let stop = caretStop(for: direction, flags: flags)
        if (direction == .up || direction == .down), stop == nil {
            let carets = isMultiCursorActive
                ? currentSelectionEnds.map(\.active)
                : [selectionEnds?.active ?? selection?.location ?? 0]
            beginVerticalMoves(from: carets)
        } else {
            forgetVerticalGoals()
        }
        defer {
            if (direction == .up || direction == .down), stop == nil { endVerticalMoves() }
        }
        if flags.contains(.shift), isMultiCursorActive {
            extendAllSelections(in: direction, stop: stop)
            return
        }
        if !flags.contains(.shift), isMultiCursorActive {
            if let stop {
                moveAllSelections(to: { caretStopLocation(stop, from: $0, direction: textDirection) }, direction: textDirection)
            } else {
                moveAllSelections(in: direction)
            }
            return
        }
        if let stop {
            moveSelectionToCaretStop(stop, direction: textDirection, extending: flags.contains(.shift))
        } else {
            moveSelectionByCharacter(in: direction, extending: flags.contains(.shift))
        }
    }

    /// Where a modified arrow key moves the caret: ⌘←/→ to the line boundary (Smart Home),
    /// ⌘↑/↓ to the document boundary, ⌥ + arrow to the next word stop.
    private func caretStop(for direction: EditorTextLayoutDirection, flags: NSEvent.ModifierFlags) -> CaretStop? {
        if flags.contains(.command) {
            return direction == .up || direction == .down ? .document : .line
        }
        if flags.contains(.option) {
            return .word
        }
        return nil
    }

    /// Keyboard caret moves end the typing undo group, so ⌘Z undoes only the run typed since. A
    /// selection set in code does not: hosts set one between the edits of a single undo step.
    private func moveSelectionToCaretStop(_ stop: CaretStop, direction: EditorTextDirection, extending: Bool) {
        timedUndoManager.endUndoGrouping()
        guard let currentRange = selection else {
            return
        }
        if extending {
            guard let ends = selectionEnds,
                  let target = caretStopLocation(stop, from: ends.active, direction: direction) else {
                return
            }
            updateSelection(anchor: ends.anchor, activeLocation: target, extending: true)
            return
        }
        let referenceIndex = direction == .backward ? currentRange.location : currentRange.upperBound
        guard let target = caretStopLocation(stop, from: referenceIndex, direction: direction) else {
            return
        }
        updateSelection(anchor: target, activeLocation: target, extending: false)
    }

    private func layoutDirectionToTextDirection(_ direction: EditorTextLayoutDirection) -> EditorTextDirection {
        switch direction {
        case .left, .up:
            return .backward
        case .right, .down:
            return .forward
        @unknown default:
            return .forward
        }
    }

    /// Anchor (fixed end) and active end (the end keyboard navigation moves) of the
    /// current selection. Falls back to treating `location` as the anchor when
    /// `selectionAnchor` doesn't match either bound — e.g. after a programmatic
    /// `selectedRange` assignment from find/go-to that didn't update the anchor.
    private var selectionEnds: (anchor: Int, active: Int)? {
        guard let selection else {
            return nil
        }
        guard selection.length > 0 else {
            return (selection.location, selection.location)
        }
        if selectionAnchor == selection.upperBound {
            return (selection.upperBound, selection.location)
        }
        return (selection.location, selection.upperBound)
    }

    /// Page Up / Page Down: every caret moves one viewport (less a line, so one line of context stays) and the
    /// view scrolls the same distance. The horizontal position is kept across consecutive page moves, so a short
    /// line in between does not lose it. Lines and the fragments of wrapped lines are located by y, so folds
    /// are honoured and a paragraph taller than the view is paged through.
    private func movePage(direction: EditorTextLayoutDirection, extending: Bool) {
        timedUndoManager.endUndoGrouping()
        endBlockSelectionUnlessSticky()
        let page = pageScrollDistance
        let delta = direction == .up ? -page : page
        func target(from location: Int, goalX: CGFloat?) -> (location: Int, x: CGFloat) {
            locationOnPage(from: location, deltaY: delta, goalX: goalX)
        }
        let carets = isMultiCursorActive ? currentSelectionEnds.map(\.active) : [selectionEnds?.active ?? selection?.location ?? 0]
        var goals: [Int: CGFloat] = [:]
        // Page and line moves share one goal column. Lines measure it without the leading inset.
        let leadingInset = layoutManager.leadingLineSpacing
        for caret in carets {
            if let goal = lineMovementController.goal(at: caret) { goals[caret] = goal + leadingInset }
        }
        var newGoals: [Int: CGFloat] = [:]
        if extending {
            if isMultiCursorActive {
                extendAllSelections { active in
                    let result = target(from: active, goalX: goals[active])
                    newGoals[result.location] = result.x
                    return result.location
                }
            } else if let ends = selectionEnds {
                let result = target(from: ends.active, goalX: goals[ends.active])
                newGoals[result.location] = result.x
                updateSelection(anchor: ends.anchor, activeLocation: result.location, extending: true)
            }
        } else if isMultiCursorActive {
            var moved: [NSRange] = []
            for range in selectedRanges {
                let from = range.length > 0 ? (direction == .up ? range.location : range.upperBound) : range.location
                let result = target(from: from, goalX: goals[from])
                newGoals[result.location] = result.x
                moved.append(NSRange(location: result.location, length: 0))
            }
            applyMappedSelections(moved)
        } else if let current = selection {
            let from = current.length > 0 ? (direction == .up ? current.location : current.upperBound) : current.location
            let result = target(from: from, goalX: goals[from])
            newGoals[result.location] = result.x
            updateSelection(anchor: result.location, activeLocation: result.location, extending: false)
        }
        lineMovementController.setGoals(newGoals.mapValues { $0 - leadingInset })
        delegate?.textInputView(self, didRequestScrollBy: CGPoint(x: 0, y: delta))
    }

    private func moveSelectionByCharacter(in direction: EditorTextLayoutDirection, extending: Bool) {
        guard let currentRange = selection else {
            return
        }
        if extending {
            guard let ends = selectionEnds else {
                return
            }
            let referencePosition = IndexedPosition(index: ends.active)
            guard let newPosition = position(from: referencePosition, in: direction, offset: 1) as? IndexedPosition else {
                return
            }
            updateSelection(anchor: ends.anchor, activeLocation: newPosition.index, extending: true)
            return
        }
        // As in NSTextView, ← and → only collapse a selection to that edge; ↑ and ↓ go on to the next line from it.
        let edge = direction == .left || direction == .up ? currentRange.location : currentRange.upperBound
        if currentRange.length > 0, direction == .left || direction == .right {
            let collapseIndex = edge
            updateSelection(anchor: collapseIndex, activeLocation: collapseIndex, extending: false)
            return
        }
        let referencePosition = IndexedPosition(index: edge)
        guard let newPosition = position(from: referencePosition, in: direction, offset: 1) as? IndexedPosition else {
            return
        }
        updateSelection(anchor: newPosition.index, activeLocation: newPosition.index, extending: false)
    }

    private func updateSelection(anchor: Int, activeLocation: Int, extending: Bool) {
        selectionAnchor = anchor
        if extending {
            setSelectedRange(from: anchor, to: activeLocation)
            // Host notify deferred via selection mutation paths / setter.
        } else {
            selection = NSRange(location: activeLocation, length: 0)
        }
    }

    private func moveAllSelectionsByCharacter(in direction: EditorTextLayoutDirection) {
        moveAllSelections(in: direction)
    }

    private func shouldInsert(characters: String, flags: NSEvent.ModifierFlags) -> Bool {
        if flags.contains(.command) || flags.contains(.control) {
            return false
        }
        if characters == "\t" || characters == "\n" || characters == "\r" {
            return true
        }
        return characters.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
    }
}

extension TextInputView: NSDraggingSource {
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? .copy : .move
    }

    fileprivate func beginTextDrag(of text: String, range: NSRange, with event: NSEvent, at point: CGPoint) {
        dragSourceRange = range
        let writer = NSPasteboardItem()
        writer.setString(text, forType: .string)
        let item = NSDraggingItem(pasteboardWriter: writer)
        let width = min(CGFloat(text.count) * 8, 240)
        item.setDraggingFrame(NSRect(x: point.x, y: point.y - 8, width: width, height: 16), contents: nil)
        beginDraggingSession(with: [item], event: event, source: self)
    }
}

extension TextInputView {
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard sender.draggingPasteboard.canReadItem(withDataConformingToTypes: [NSPasteboard.PasteboardType.string.rawValue]) else {
            return []
        }
        return (sender.draggingSource as AnyObject?) === self ? .move : .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard delegate?.textInputViewIsEditable(self) ?? true,
              let text = sender.draggingPasteboard.string(forType: .string) else {
            return false
        }
        let point = convert(sender.draggingLocation, from: nil)
        guard let index = characterIndex(at: point) else { return false }
        if (sender.draggingSource as AnyObject?) === self, let range = dragSourceRange {
            dragSourceRange = nil
            return moveDraggedText(from: range, to: index)
        }
        return insertDroppedText(text, at: index)
    }

    /// Moves the text at `range` to `index` (an offset in the text before the move) as one undo
    /// step. The host may refuse either half through `shouldChangeText`, and then nothing moves.
    @discardableResult
    func moveDraggedText(from range: NSRange, to index: Int) -> Bool {
        if index >= range.location && index <= range.upperBound {
            return true
        }
        guard let text = stringView.substring(in: range) else { return false }
        let length = (text as NSString).length
        guard shouldChangeText(in: range, replacementText: ""),
              shouldChangeText(in: NSRange(location: index, length: 0), replacementText: text) else {
            return false
        }
        let originalSelections = multiSelectionController.selections
        timedUndoManager.beginIsolatedUndoGrouping()
        let destination: Int
        if index > range.upperBound {
            replaceText(in: range, with: "", selectedRangesAfterUndo: originalSelections)
            destination = index - range.length
            replaceText(in: NSRange(location: destination, length: 0), with: text, selectedRangesAfterUndo: originalSelections)
        } else {
            replaceText(in: NSRange(location: index, length: 0), with: text, selectedRangesAfterUndo: originalSelections)
            replaceText(in: NSRange(location: range.location + length, length: range.length), with: "",
                        selectedRangesAfterUndo: originalSelections)
            destination = index
        }
        timedUndoManager.endUndoGrouping()
        selection = NSRange(location: destination, length: length)
        return true
    }

    /// Inserts text dropped from elsewhere at `index` as its own undo step, with the editor's line
    /// endings, unless the host refuses it.
    @discardableResult
    func insertDroppedText(_ text: String, at index: Int) -> Bool {
        let prepared = prepareTextForInsertion(text)
        let target = NSRange(location: index, length: 0)
        guard shouldChangeText(in: target, replacementText: prepared) else { return false }
        timedUndoManager.beginIsolatedUndoGrouping()
        replaceText(in: target, with: prepared)
        timedUndoManager.endUndoGrouping()
        selection = NSRange(location: index, length: (prepared as NSString).length)
        return true
    }
}

private let keymapLog = Logger(subsystem: "Penumbra", category: "Keymap")
