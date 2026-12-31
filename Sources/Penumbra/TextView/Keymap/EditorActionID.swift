import Foundation

/// Identifies an editor action that a keystroke can be bound to.
///
/// Actions are the stable vocabulary shared by ``Keymap`` (keystroke → action), the
/// command palette's "Find Action" mode (action → keystroke, via ``Keymap/stroke(for:)``),
/// and ``TextView/perform(_:)`` (action → behavior). Host apps can define their own IDs with
/// ``init(_:)`` and handle them through ``TextView/editorActionHandler``.
public struct EditorActionID: Hashable, Sendable, RawRepresentable, CustomStringConvertible {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    public var description: String { rawValue }

    /// A short, human-readable title, shown by the command palette's "Find Action" mode.
    /// Falls back to a spaced-out form of ``rawValue`` for host-defined actions.
    public var title: String {
        Self.builtInTitles[self] ?? Self.humanized(rawValue)
    }

    private static func humanized(_ raw: String) -> String {
        var result = ""
        for character in raw {
            if character.isUppercase, !result.isEmpty {
                result.append(" ")
            }
            result.append(character)
        }
        return result.prefix(1).uppercased() + result.dropFirst()
    }
}

public extension EditorActionID {
    // Selection & multi-caret
    static let selectLines = EditorActionID("selectLines")
    static let selectNextOccurrence = EditorActionID("selectNextOccurrence")
    static let selectPreviousOccurrence = EditorActionID("selectPreviousOccurrence")
    static let splitSelectionIntoLines = EditorActionID("splitSelectionIntoLines")
    static let selectAllOccurrences = EditorActionID("selectAllOccurrences")
    static let skipCurrentOccurrence = EditorActionID("skipCurrentOccurrence")
    static let addCaretsToLineEnds = EditorActionID("addCaretsToLineEnds")
    static let addCaretsToLineStarts = EditorActionID("addCaretsToLineStarts")
    static let addCaretAbove = EditorActionID("addCaretAbove")
    static let addCaretBelow = EditorActionID("addCaretBelow")
    static let undoLastCaretChange = EditorActionID("undoLastCaretChange")
    /// Drops the occurrence most recently added by "select next occurrence" (⌃⇧G in the IntelliJ keymap).
    static let unselectLastOccurrence = EditorActionID("unselectLastOccurrence")
    /// Moves each caret to the bracket matching the one beside it, or to the enclosing opening
    /// bracket (⌃M in the IntelliJ keymap).
    static let goToMatchingBracket = EditorActionID("goToMatchingBracket")
    static let selectNextSyntaxNode = EditorActionID("selectNextSyntaxNode")
    static let selectPreviousSyntaxNode = EditorActionID("selectPreviousSyntaxNode")
    static let expandSelection = EditorActionID("expandSelection")
    static let shrinkSelection = EditorActionID("shrinkSelection")
    static let toggleColumnSelectionMode = EditorActionID("toggleColumnSelectionMode")

    // Line & block editing
    static let duplicateLines = EditorActionID("duplicateLines")
    static let deleteLines = EditorActionID("deleteLines")
    static let moveLineUp = EditorActionID("moveLineUp")
    static let moveLineDown = EditorActionID("moveLineDown")
    static let moveStatementUp = EditorActionID("moveStatementUp")
    static let moveStatementDown = EditorActionID("moveStatementDown")
    static let joinLines = EditorActionID("joinLines")
    static let surroundWith = EditorActionID("surroundWith")
    static let indentLines = EditorActionID("indentLines")
    static let outdentLines = EditorActionID("outdentLines")
    static let reformatCode = EditorActionID("reformatCode")
    static let toggleComment = EditorActionID("toggleComment")
    /// Wraps the selection (or the caret's line) in the language's block-comment delimiters, or
    /// removes them. ⌥⌘/ in the IntelliJ keymap.
    static let toggleBlockComment = EditorActionID("toggleBlockComment")
    static let insertLineAbove = EditorActionID("insertLineAbove")
    static let insertLineBelow = EditorActionID("insertLineBelow")
    /// Moves every caret to the end of its line and presses Enter there, leaving the line
    /// intact (IntelliJ's Start New Line, ⇧⏎ in the IntelliJ keymap).
    static let startNewLine = EditorActionID("startNewLine")
    /// Finishes the statement on the caret's line: closes brackets, adds `;` or a `{}` body, then
    /// starts a new line (⇧⌘↵ in the IntelliJ keymap). Languages without C-style structure just
    /// start a new line.
    static let completeStatement = EditorActionID("completeStatement")
    /// Lists postfix templates when a receiver precedes the caret, and live templates otherwise.
    /// ⌘J in the IntelliJ keymap.
    static let insertLiveTemplate = EditorActionID("insertLiveTemplate")
    /// Accepts the whole inline (full line) suggestion.
    static let acceptInlineProposal = EditorActionID("acceptInlineProposal")
    /// Accepts the next word of the inline suggestion.
    static let acceptInlineProposalWord = EditorActionID("acceptInlineProposalWord")
    /// Accepts the current line of the inline suggestion.
    static let acceptInlineProposalLine = EditorActionID("acceptInlineProposalLine")
    /// Dismisses the inline suggestion.
    static let dismissInlineProposal = EditorActionID("dismissInlineProposal")
    /// Opens the inline assist prompt: rewrite the selection (or write code at the caret) from an
    /// instruction, with the host's AI model. ⌃↩ (⌃\ in the IntelliJ preset, where ⌃↩ sends an HTTP request).
    static let inlineAssist = EditorActionID("inlineAssist")
    /// Applies the inlay hint at the caret as text (a hint that offers an edit, such as an inferred type). Unbound by default.
    static let applyInlayHint = EditorActionID("applyInlayHint")
    /// Follows the link in the inlay hint at the caret (a type name leading to its declaration). Unbound by default.
    static let followInlayHintLink = EditorActionID("followInlayHintLink")
    /// Shows or hides inlay hints. The host owns the setting, so it handles this. Unbound by default.
    static let toggleInlayHints = EditorActionID("toggleInlayHints")
    static let sortLinesAscending = EditorActionID("sortLinesAscending")
    static let reverseLines = EditorActionID("reverseLines")
    /// Selects the contents of the innermost brackets or quotes around each selection; again, the pair with its
    /// delimiters; again, the next pair out.
    static let selectInsidePair = EditorActionID("selectInsidePair")
    /// Removes the innermost brackets or quotes around the selection, keeping what they enclose.
    static let unwrapSelection = EditorActionID("unwrapSelection")
    static let sortLinesDescending = EditorActionID("sortLinesDescending")
    /// Cycles selected text (or the word at each caret) lower → UPPER → Title. Bound to ⌘⇧U.
    static let toggleCase = EditorActionID("toggleCase")

    // View
    static let toggleMethodSeparators = EditorActionID("toggleMethodSeparators")
    static let toggleOccurrenceHighlighting = EditorActionID("toggleOccurrenceHighlighting")
    static let collapseRegion = EditorActionID("collapseRegion")
    static let expandRegion = EditorActionID("expandRegion")
    static let collapseAllRegions = EditorActionID("collapseAllRegions")
    static let expandAllRegions = EditorActionID("expandAllRegions")
    static let collapseRegionRecursively = EditorActionID("collapseRegionRecursively")
    static let expandRegionRecursively = EditorActionID("expandRegionRecursively")

    // Find
    static let toggleFindPanel = EditorActionID("toggleFindPanel")
    static let toggleReplacePanel = EditorActionID("toggleReplacePanel")
    /// Selects the next / previous match of the last find query, with or without the find panel
    /// open. With no query yet it opens the panel. ⌘G / ⇧⌘G in the IntelliJ keymap.
    static let findNext = EditorActionID("findNext")
    static let findPrevious = EditorActionID("findPrevious")
    /// Disk-wide project search. Presented by the command palette; hosts supply the search
    /// backend via ``EditorIntelligenceController``.
    static let findInFiles = EditorActionID("findInFiles")

    // Palette / navigation
    static let searchEverywhere = EditorActionID("searchEverywhere")
    static let findAction = EditorActionID("findAction")
    static let quickOpenFile = EditorActionID("quickOpenFile")
    static let recentFiles = EditorActionID("recentFiles")
    static let recentLocations = EditorActionID("recentLocations")
    static let goToSymbol = EditorActionID("goToSymbol")
    static let goToLine = EditorActionID("goToLine")
    /// Lists the host's tool windows (Terminal, Problems, …) and opens the one chosen. IntelliJ has
    /// no default key for it; it is reachable from Find Action and Search Everywhere.
    static let goToTool = EditorActionID("goToTool")
    /// Lists the declarations of the focused file, filtered as you type (File Structure, ⌘F12 in
    /// the IntelliJ keymap). ``goToSymbol`` searches every indexed document instead.
    static let goToFileSymbol = EditorActionID("goToFileSymbol")
    static let toggleMarkdownPreview = EditorActionID("toggleMarkdownPreview")
    static let goToDefinition = EditorActionID("goToDefinition")
    static let goToImplementation = EditorActionID("goToImplementation")
    static let goToSuperMethod = EditorActionID("goToSuperMethod")
    /// Jumps to the declaration of the type of the symbol at the caret: a variable's or field's
    /// class, a method's return type, an expression's type (⌃⇧B in the IntelliJ keymap).
    static let goToTypeDefinition = EditorActionID("goToTypeDefinition")
    static let findUsages = EditorActionID("findUsages")
    /// Lists the other implementations of the methods the method at the caret overrides or
    /// implements (IntelliJ's Show Siblings).
    static let showSiblings = EditorActionID("showSiblings")
    /// Copies a reference to the symbol at the caret (`pkg.Class#method(params)`), from
    /// command completion in read-only files.
    static let copyReference = EditorActionID("copyReference")
    /// Jumps to the next / previous error or warning, across files (F2 / ⇧F2 in the IntelliJ
    /// keymap). The host owns the problem list, so it handles these through
    /// ``TextView/editorActionHandler``.
    static let goToNextProblem = EditorActionID("goToNextProblem")
    static let goToPreviousProblem = EditorActionID("goToPreviousProblem")
    static let navigateBack = EditorActionID("navigateBack")
    static let navigateForward = EditorActionID("navigateForward")
    /// Jumps to where the text was last edited; again for the edit before it (⇧⌘⌫ in the IntelliJ
    /// keymap). Works across documents through the shared ``NavigationHistory``.
    static let lastEditLocation = EditorActionID("lastEditLocation")
    /// Moves the caret to the next / previous method name (⌃↓ / ⌃↑ in the IntelliJ keymap).
    static let nextMethod = EditorActionID("nextMethod")
    static let previousMethod = EditorActionID("previousMethod")
    /// Moves the caret to the opening brace of the code block around it, or just after its closing
    /// brace (⌥⌘[ / ⌥⌘] in the IntelliJ keymap); the `select` variants extend the selection (⇧).
    /// Jumps to the next / previous changed line (the gutter's change stripe), wrapping around
    /// (⌃⌥⇧↓ / ⌃⌥⇧↑ in the IntelliJ keymap).
    static let nextChange = EditorActionID("nextChange")
    static let previousChange = EditorActionID("previousChange")
    /// Offers the places to show the current file in: Explorer, Finder, Structure, a terminal.
    /// The host owns those, so it handles this through ``TextView/editorActionHandler``. It has
    /// no key of its own: ⌥F1 is Umbra's Reveal in Explorer under the IntelliJ preset.
    static let selectIn = EditorActionID("selectIn")
    static let moveToCodeBlockStart = EditorActionID("moveToCodeBlockStart")
    static let moveToCodeBlockEnd = EditorActionID("moveToCodeBlockEnd")
    static let selectToCodeBlockStart = EditorActionID("selectToCodeBlockStart")
    static let selectToCodeBlockEnd = EditorActionID("selectToCodeBlockEnd")
    /// Show completions at the caret. Bound to Control-Space in the shipped keymaps.
    static let triggerCompletion = EditorActionID("triggerCompletion")
    /// Shows the documentation of the symbol at the caret right away (F1, ⌃J), instead of waiting
    /// for the caret to rest.
    static let quickDocumentation = EditorActionID("quickDocumentation")
    /// Shows the message of the error or warning at the caret in a popup (⌘F1; IntelliJ's Show
    /// Error Description).
    static let showErrorDescription = EditorActionID("showErrorDescription")
    /// Shows the signatures of the call around the caret, with the argument being typed
    /// highlighted, from anywhere inside its argument list (⌘P in the IntelliJ keymap). Needs a
    /// ``SignatureHelpProviding`` on ``EditorIntelligenceServices``.
    static let showParameterInfo = EditorActionID("showParameterInfo")
    /// Shows the supertype/subtype hierarchy of the type at the caret (⌃H in the IntelliJ keymap).
    /// The host presents it: see ``EditorIntelligenceController/onRequestTypeHierarchy``.
    static let typeHierarchy = EditorActionID("typeHierarchy")
    /// Shows the hierarchy of the method at the caret: the classes that declare it and the ones
    /// below them, each marked by what it does with it (⇧⌘H in the IntelliJ keymap).
    static let methodHierarchy = EditorActionID("methodHierarchy")
    /// Shows the callers and callees of the method at the caret (⌃⌥H in the IntelliJ keymap).
    static let callHierarchy = EditorActionID("callHierarchy")
    /// Quick fixes and refactorings at the caret. Bound to Option-Return.
    static let showContextActions = EditorActionID("showContextActions")
    /// Removes unused imports and sorts the rest (and whatever else the language's organize-imports action does).
    static let optimizeImports = EditorActionID("optimizeImports")
    /// Renames the symbol at the caret across the project, after a preview. Bound to ⇧F6 in the
    /// IntelliJ keymap; needs a ``RenameProviding`` and the host hooks on
    /// ``EditorIntelligenceController`` (`onRequestRename`, `onPresentRenamePlan`).
    static let rename = EditorActionID("rename")
    /// Extracts the selected expression into a local variable. Bound to ⌥⌘V in the IntelliJ keymap.
    static let extractVariable = EditorActionID("extractVariable")
    /// Extracts the selected expression into an instance field (⌥⌘F in the IntelliJ keymap).
    static let extractField = EditorActionID("extractField")
    /// Extracts the selected expression into a static final constant (⌥⌘C in the IntelliJ keymap).
    static let extractConstant = EditorActionID("extractConstant")
    /// Extracts the selection into a new private method (⌥⌘M in the IntelliJ keymap).
    static let extractMethod = EditorActionID("extractMethod")
    /// Inlines a local variable at the caret (⌥⌘N in the IntelliJ keymap).
    static let inlineVariable = EditorActionID("inlineVariable")
    /// Inlines a private method at the caret (⌥⌘N in the IntelliJ keymap).
    static let inlineMethod = EditorActionID("inlineMethod")
    /// Changes the method signature at the caret (⌃F6 in the IntelliJ keymap).
    static let changeSignature = EditorActionID("changeSignature")
    /// Encapsulates the field at the caret (⌥⌘E in the IntelliJ keymap).
    static let encapsulateField = EditorActionID("encapsulateField")
    /// Inserts getter/setter methods for the field at the caret.
    static let generateAccessors = EditorActionID("generateAccessors")
    /// Generates a constructor, getters/setters or `toString()` in the type at the caret. Unbound
    /// by default: ⌘N is New File in Umbra's menus.
    static let generate = EditorActionID("generate")
    /// Moves the top-level class at the caret to another package (F6 in the IntelliJ keymap).
    static let moveClass = EditorActionID("moveClass")
    /// Extracts an interface from the class at the caret, and can use it in place of the class where that compiles.
    static let extractInterface = EditorActionID("extractInterface")
    /// Deletes the symbol at the caret when it has no usages.
    static let safeDelete = EditorActionID("safeDelete")
    /// Moves a method or field from a class to its superclass.
    static let pullUp = EditorActionID("pullUp")
    /// Moves a method or field from an abstract class into its direct subclasses.
    static let pushDown = EditorActionID("pushDown")
    /// Moves a method or field to another class.
    static let moveMembers = EditorActionID("moveMembers")
    /// Extracts the non-private instance members of a class into a new superclass.
    static let extractSuperclass = EditorActionID("extractSuperclass")
    /// Renames the file's package and its subpackages.
    static let renamePackage = EditorActionID("renamePackage")
    /// Completions of the expected type. Bound to Control-Shift-Space.
    static let triggerSmartCompletion = EditorActionID("triggerSmartCompletion")

    internal static let builtInTitles: [EditorActionID: String] = [
        .selectLines: "Select Line",
        .selectNextOccurrence: "Select Next Occurrence",
        .selectPreviousOccurrence: "Select Previous Occurrence",
        .splitSelectionIntoLines: "Split Selection into Lines",
        .selectAllOccurrences: "Select All Occurrences",
        .skipCurrentOccurrence: "Skip Current Occurrence",
        .addCaretsToLineEnds: "Add Carets to Line Ends",
        .addCaretsToLineStarts: "Add Carets to Line Starts",
        .addCaretAbove: "Add Caret Above",
        .addCaretBelow: "Add Caret Below",
        .undoLastCaretChange: "Undo Last Caret Change",
        .unselectLastOccurrence: "Unselect Last Occurrence",
        .goToMatchingBracket: "Move Caret to Matching Brace",
        .selectNextSyntaxNode: "Select Next Syntax Node",
        .selectPreviousSyntaxNode: "Select Previous Syntax Node",
        .expandSelection: "Extend Selection",
        .shrinkSelection: "Shrink Selection",
        .toggleColumnSelectionMode: "Toggle Column Selection Mode",
        .duplicateLines: "Duplicate Line",
        .deleteLines: "Delete Line",
        .moveLineUp: "Move Line Up",
        .moveLineDown: "Move Line Down",
        .moveStatementUp: "Move Statement Up",
        .moveStatementDown: "Move Statement Down",
        .joinLines: "Join Lines",
        .surroundWith: "Surround With…",
        .indentLines: "Indent Lines",
        .outdentLines: "Unindent Lines",
        .reformatCode: "Reformat Code",
        .toggleComment: "Toggle Line Comment",
        .toggleBlockComment: "Toggle Block Comment",
        .insertLineAbove: "Insert Line Above",
        .insertLineBelow: "Insert Line Below",
        .startNewLine: "Start New Line",
        .completeStatement: "Complete Current Statement",
        .insertLiveTemplate: "Insert Live Template",
        .acceptInlineProposal: "Insert Inline Proposal",
        .acceptInlineProposalWord: "Insert Inline Proposal Word",
        .acceptInlineProposalLine: "Insert Inline Proposal Line",
        .inlineAssist: "Inline Assist (Rewrite with AI)",
        .dismissInlineProposal: "Dismiss Inline Proposal",
        .applyInlayHint: "Apply Inlay Hint at Caret",
        .followInlayHintLink: "Follow Inlay Hint Link",
        .toggleInlayHints: "Toggle Inlay Hints",
        .sortLinesAscending: "Sort Lines Ascending",
        .sortLinesDescending: "Sort Lines Descending",
        .reverseLines: "Reverse Lines",
        .selectInsidePair: "Select Inside Brackets or Quotes",
        .unwrapSelection: "Unwrap Brackets or Quotes",
        .toggleCase: "Toggle Case",
        .toggleMethodSeparators: "Toggle Method Separators",
        .toggleOccurrenceHighlighting: "Toggle Highlighting of Occurrences",
        .collapseRegion: "Collapse Code Block",
        .expandRegion: "Expand Code Block",
        .collapseAllRegions: "Collapse All Code Blocks",
        .expandAllRegions: "Expand All Code Blocks",
        .collapseRegionRecursively: "Collapse Code Block Recursively",
        .expandRegionRecursively: "Expand Code Block Recursively",
        .toggleFindPanel: "Find…",
        .toggleReplacePanel: "Replace…",
        .findNext: "Find Next",
        .findPrevious: "Find Previous",
        .findInFiles: "Find in Files…",
        .searchEverywhere: "Search Everywhere",
        .findAction: "Command Palette…",
        .quickOpenFile: "Go to File…",
        .recentFiles: "Recent Files",
        .recentLocations: "Recent Locations",
        .goToSymbol: "Go to Symbol…",
        .goToLine: "Go to Line…",
        .goToTool: "Go to Tool Window…",
        .goToFileSymbol: "File Structure…",
        .toggleMarkdownPreview: "Toggle Markdown Preview",
        .goToDefinition: "Go to Definition",
        .goToImplementation: "Go to Implementation",
        .goToSuperMethod: "Go to Super Method",
        .goToTypeDefinition: "Go to Type Declaration",
        .findUsages: "Find Usages",
        .copyReference: "Copy Reference",
        .goToNextProblem: "Go to Next Problem",
        .goToPreviousProblem: "Go to Previous Problem",
        .navigateBack: "Back",
        .navigateForward: "Forward",
        .lastEditLocation: "Last Edit Location",
        .nextMethod: "Next Method",
        .previousMethod: "Previous Method",
        .selectIn: "Select In…",
        .nextChange: "Next Change",
        .previousChange: "Previous Change",
        .moveToCodeBlockStart: "Move Caret to Code Block Start",
        .moveToCodeBlockEnd: "Move Caret to Code Block End",
        .selectToCodeBlockStart: "Move Caret to Code Block Start with Selection",
        .selectToCodeBlockEnd: "Move Caret to Code Block End with Selection",
        .triggerCompletion: "Code Completion",
        .triggerSmartCompletion: "Smart Type Completion",
        .rename: "Rename…",
        .extractVariable: "Extract Variable…",
        .extractField: "Extract Field…",
        .extractConstant: "Extract Constant…",
        .extractMethod: "Extract Method…",
        .inlineVariable: "Inline Variable",
        .inlineMethod: "Inline Method",
        .changeSignature: "Change Method Signature…",
        .encapsulateField: "Encapsulate Field",
        .generateAccessors: "Generate Getter and Setter",
        .generate: "Generate…",
        .moveClass: "Move Class…",
        .extractInterface: "Extract Interface…",
        .safeDelete: "Safe Delete",
        .pullUp: "Pull Up…",
        .pushDown: "Push Down…",
        .moveMembers: "Move Members…",
        .extractSuperclass: "Extract Superclass…",
        .renamePackage: "Rename Package…",
        .typeHierarchy: "Type Hierarchy",
        .methodHierarchy: "Method Hierarchy",
        .callHierarchy: "Call Hierarchy",
        .showSiblings: "Show Siblings",
        .quickDocumentation: "Quick Documentation",
        .showErrorDescription: "Show Error Description",
        .showParameterInfo: "Parameter Info",
        .showContextActions: "Show Context Actions",
        .optimizeImports: "Optimize Imports"
    ]
}
