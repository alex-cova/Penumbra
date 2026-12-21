@preconcurrency import AppKit

public extension CommandRegistry {
    /// The actions offered by "Find Action" in the default build: every ``EditorActionID`` with
    /// a built-in title. Navigation/palette actions are included so a host that wires
    /// ``TextView/editorActionHandler`` gets them too.
    static let findActionIDs: [EditorActionID] = [
        .expandSelection, .shrinkSelection, .selectLines, .selectNextOccurrence, .selectPreviousOccurrence, .splitSelectionIntoLines,
        .selectNextSyntaxNode, .selectPreviousSyntaxNode,
        .selectAllOccurrences, .skipCurrentOccurrence, .addCaretsToLineEnds, .addCaretsToLineStarts,
        .addCaretAbove, .addCaretBelow, .undoLastCaretChange, .unselectLastOccurrence,
        .goToMatchingBracket, .toggleColumnSelectionMode,
        .duplicateLines, .deleteLines, .moveLineUp, .moveLineDown,
        .moveStatementUp, .moveStatementDown, .joinLines, .surroundWith,
        .indentLines, .outdentLines, .reformatCode,
        .toggleComment, .toggleBlockComment, .insertLineAbove, .insertLineBelow, .startNewLine, .completeStatement, .insertLiveTemplate,
        .sortLinesAscending, .sortLinesDescending, .reverseLines, .selectInsidePair, .unwrapSelection, .toggleCase,
        .toggleMethodSeparators, .toggleOccurrenceHighlighting,
        .collapseRegion, .expandRegion, .collapseAllRegions, .expandAllRegions,
        .collapseRegionRecursively, .expandRegionRecursively,
        .toggleFindPanel, .toggleReplacePanel, .findNext, .findPrevious, .findInFiles,
        .searchEverywhere, .findAction, .quickOpenFile, .recentFiles, .recentLocations, .goToSymbol, .goToFileSymbol, .goToTool, .goToLine,
        .toggleMarkdownPreview,
        .goToDefinition, .goToImplementation, .goToSuperMethod, .goToTypeDefinition, .findUsages, .goToNextProblem, .goToPreviousProblem, .navigateBack, .navigateForward, .lastEditLocation, .nextMethod, .previousMethod,
        .nextChange, .previousChange, .selectIn, .moveToCodeBlockStart, .moveToCodeBlockEnd, .selectToCodeBlockStart, .selectToCodeBlockEnd,
        .triggerCompletion, .triggerSmartCompletion, .inlineAssist,
        .acceptInlineProposal, .acceptInlineProposalWord, .acceptInlineProposalLine, .dismissInlineProposal,
        .quickDocumentation, .showErrorDescription, .showParameterInfo, .showContextActions, .optimizeImports,
        .rename,
        .extractVariable, .extractField, .extractConstant, .extractMethod,
        .inlineVariable, .inlineMethod,
        .changeSignature, .encapsulateField, .generateAccessors, .generate,
        .moveClass, .extractInterface, .safeDelete,
        .typeHierarchy, .methodHierarchy, .callHierarchy, .showSiblings, .copyReference,
        .applyInlayHint, .followInlayHintLink, .toggleInlayHints
    ]

    private static let searchAliases: [EditorActionID: [String]] = [
        .selectNextOccurrence: ["Select Next Match", "Add Selection to Next Find Match"],
        .selectPreviousOccurrence: ["Select Previous Match", "Add Selection to Previous Find Match"],
        .selectAllOccurrences: ["Select All Matches"],
        .skipCurrentOccurrence: ["Skip Match", "Skip Occurrence"],
        .undoLastCaretChange: ["Undo Selection", "Cursor Undo"],
        .selectNextSyntaxNode: ["Select Next Sibling"],
        .selectPreviousSyntaxNode: ["Select Previous Sibling"],
        .expandSelection: ["Select Larger Syntax Node", "Grow Selection"],
        .shrinkSelection: ["Select Smaller Syntax Node"],
        .acceptInlineProposal: ["Accept Inline Suggestion", "Accept Edit Prediction"],
        .acceptInlineProposalWord: ["Accept Next Word", "Accept Word"],
        .acceptInlineProposalLine: ["Accept Next Line", "Accept Line"],
        .dismissInlineProposal: ["Dismiss Inline Suggestion", "Hide Edit Prediction"]
    ]

    /// Registers one command per ``findActionIDs`` entry, each performing the action through
    /// `textView` and displaying its current shortcut from `textView.keymap`.
    func registerBuiltInActions(for textView: TextView, group: String = "Editor") {
        for id in Self.findActionIDs {
            var command = EditorCommand(
                id: "action.\(id.rawValue)",
                title: id.title,
                group: group,
                shortcutDisplay: textView.keymap.stroke(for: id)?.displayString,
                action: { [weak textView] in textView?.perform(id) }
            )
            command.aliases = Self.searchAliases[id] ?? []
            command.currentShortcut = { [weak textView] in textView?.keymap.stroke(for: id)?.displayString }
            switch id {
            case .acceptInlineProposal, .acceptInlineProposalWord, .acceptInlineProposalLine, .dismissInlineProposal:
                command.isVisible = { [weak textView] in textView?.inlineCompletion != nil }
            default:
                break
            }
            register(command)
        }
    }
}
