import func EditorIntelligence.runDetached
import AppKit
import Foundation
import GitIntelligence
import Penumbra

/// What the change stripe's marks offer: a click opens a popover on the hunk (what the last commit had there, roll it
/// back, stage it, see it in the diff, copy the old text, step to the next one), and the editor's menu rolls back the
/// change at the caret. Every action reads the file and `HEAD` again when it runs, so a hunk that moved or went away
/// while the popover was open is not applied to the wrong lines.
extension IDEWorkspace {
    // MARK: - The popover

    /// Opens the popover for a click on a mark of `textView`'s change stripe.
    func showChangePopover(_ click: GutterChangeClick, in textView: TextView) {
        guard let url = textView.documentURL?.standardizedFileURL,
              let relative = gitStatus.repositoryRelativePath(for: url.path) else { return }
        let change = click.change
        let line = change.line - 1
        let status = gitStatus
        Task { [weak self, weak textView] in
            let head = await status.headContents(relativePath: relative)
            guard let self, let textView, head.found else { return }
            let export = textView.exportDocumentText()
            let buffer = await runDetached { export.materializeUTF16Text() }
            let hunk = IDEChangeMarkerPresentation.hunk(head: head.data, buffer: buffer, line: line)
            let isNewFile = head.data == nil
            let isDirty = self.isDirty(textView)
            var actions = IDEChangePopoverActions(
                showDiff: { [weak self] in self?.showDiff(ofChangeAtLine: line, url: url, relativePath: relative) },
                previous: { [weak self, weak textView] in
                    if let textView { self?.stepFromChange(atLine: line, in: textView, forward: false) }
                },
                next: { [weak self, weak textView] in
                    if let textView { self?.stepFromChange(atLine: line, in: textView, forward: true) }
                }
            )
            if hunk != nil {
                actions.rollback = { [weak self, weak textView] in
                    if let textView { self?.rollbackChange(atLine: line, in: textView, announcing: true) }
                }
            }
            if let hunk, !hunk.oldText.isEmpty {
                actions.copyOldText = {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(hunk.oldText, forType: .string)
                }
            }
            if !isNewFile {
                if isDirty {
                    actions.stageDisabledReason = "Save the file to stage this change"
                } else {
                    actions.stage = { [weak self, weak textView] in
                        if let textView { self?.stageChange(atLine: line, in: textView) }
                    }
                }
            }
            self.changePopover.present(change: change, hunk: hunk, isNewFile: isNewFile, actions: actions, click: click)
        }
    }

    private func isDirty(_ textView: TextView) -> Bool {
        for pane in workbench.panes where host(for: pane.id).textView === textView {
            return pane.selectedDocument?.isDirty ?? false
        }
        return false
    }

    // MARK: - Rolling back

    /// Rolls the change under the caret back to the last committed text (one undo step).
    func rollbackChangeAtCaret() {
        let pane = workbench.activePane
        guard let document = pane.selectedDocument, document.contentKind == .text, let url = document.url,
              gitStatus.repositoryRelativePath(for: url.standardizedFileURL.path) != nil else {
            showGitNotice("No Change", "The active file is not in a git repository.")
            return
        }
        let textView = host(for: pane.id).textView
        rollbackChange(atLine: textView.textLocation(at: textView.selectedRange.location)?.lineNumber ?? 0, in: textView, announcing: true)
    }

    /// Puts the block of lines at `line` (0-based) of `textView`'s file back to what `HEAD` has, as one undo step.
    /// The buffer is read after git has answered, since it may have changed meanwhile.
    func rollbackChange(atLine line: Int, in textView: TextView, announcing: Bool) {
        guard let url = textView.documentURL?.standardizedFileURL,
              let relative = gitStatus.repositoryRelativePath(for: url.path) else { return }
        let status = gitStatus
        Task { [weak self, weak textView] in
            let head = await status.headContents(relativePath: relative)
            guard let self, let textView, head.found else { return }
            let buffer = textView.text
            guard let hunk = IDEChangeMarkerPresentation.hunk(head: head.data, buffer: buffer, line: line) else {
                if announcing {
                    self.showGitNotice("No Change Here", "That block is not changed, or the file has no committed version.")
                }
                return
            }
            textView.replace(hunk.rollbackRange, withText: hunk.rollbackText)
        }
    }

    // MARK: - Staging

    /// Stages the block of lines at `line` (0-based) of the saved file: the hunk between the index and the file on
    /// disk that covers it, which is not always the one the stripe shows (part of a change may be staged already).
    func stageChange(atLine line: Int, in textView: TextView) {
        guard let url = textView.documentURL?.standardizedFileURL,
              let relative = gitStatus.repositoryRelativePath(for: url.path) else { return }
        if isDirty(textView) {
            showGitNotice("Save First", "Unsaved editor text is not in the index. Save the file, then stage the change.")
            return
        }
        let status = gitStatus
        Task { [weak self] in
            async let indexSide = status.diffContent(.revision(.index, relativePath: relative))
            async let diskSide = status.diffContent(.workingTree(path: url.path))
            let (index, disk) = await (indexSide, diskSide)
            guard let self else { return }
            guard case .text(let indexText) = index, case .text(let diskText) = disk else {
                self.showGitNotice("Cannot Stage Here", "This file is new to git, binary, or not UTF-8. Stage the whole file from the Changes tab.")
                return
            }
            if indexText.contains(/\r(?!\n)/) || diskText.contains(/\r(?!\n)/) {
                self.showGitNotice("Cannot Stage Here", "The file has a lone carriage return, which git does not count as a line break. Stage the whole file.")
                return
            }
            let left = IDEDiffText(indexText)
            let right = IDEDiffText(diskText)
            let chunks = IDEDiffComputer.lineChunks(left: left, right: right, maximumMiddle: IDEChangeMarkerPresentation.maximumMiddleLineCount)
            guard let chunk = chunks.first(where: { $0.right.contains(line) || ($0.right.isEmpty && $0.right.lowerBound == line) }) else {
                self.showGitNotice("Already Staged", "This change is already in the index.")
                return
            }
            guard let patch = IDEDiffPatchBuilder.patch(for: chunk, left: left, right: right, path: relative) else {
                self.showGitNotice("Cannot Stage Here", "Only a final line break changed here. Stage the whole file.")
                return
            }
            let blob = await status.indexBlobID(relativePath: relative)
            if let failure = await status.applyHunk(GitHunkApply(relativePath: relative, baseBlobID: blob, patch: patch, reverse: false)) {
                self.showGitNotice("Could Not Stage", failure)
            }
        }
    }

    // MARK: - Diff and navigation

    /// The file against `HEAD` in a diff tab, opened on the change at `line` (0-based).
    func showDiff(ofChangeAtLine line: Int, url: URL, relativePath: String) {
        diffs.openDiff(
            .workingTree(path: url.path, relativePath: relativePath, against: .head, revisionTitle: "HEAD"),
            revealingRightLine: line
        )
    }

    /// Moves the caret to the change at `line` and on to the one before or after it.
    func stepFromChange(atLine line: Int, in textView: TextView, forward: Bool) {
        if let start = textView.location(at: TextLocation(lineNumber: line, column: 0)) {
            textView.selectedRange = NSRange(location: start, length: 0)
        }
        textView.goToChange(forward: forward)
    }
}
