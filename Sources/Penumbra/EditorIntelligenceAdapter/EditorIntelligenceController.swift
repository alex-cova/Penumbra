@preconcurrency import AppKit
import EditorIntelligence
import os

// swiftlint:disable file_length

/// Debug-level completion tracing: `log stream --level debug --predicate 'subsystem == "Penumbra" && category == "Completion"'`.
let completionLog = Logger(subsystem: "Penumbra", category: "Completion")

/// Optional LSP and workspace services wired into ``EditorIntelligenceController``.
public struct EditorIntelligenceServices {
    public var formattingProvider: (any FormattingProviding)?
    /// Parameter info after `(`/`,` and after accepting a method completion. Any
    /// ``SignatureHelpProviding`` works: ``LSPSignatureHelpProvider`` or a native one.
    public var signatureHelpProvider: (any SignatureHelpProviding)?
    public var codeActionProvider: (any CodeActionProviding)?
    /// Language-aware rename behind ``EditorActionID/rename``.
    public var renameProvider: (any RenameProviding)?
    /// Selection-based refactorings (extract variable, …).
    public var refactoringProvider: (any RefactoringProviding)?
    /// Constructor, accessor and `toString()` generation behind ``EditorActionID/generate``.
    public var codeGenerationProvider: (any CodeGenerationProviding)?
    /// Language-aware breadcrumbs, tried before the ones derived from ``symbolIndex``.
    public var breadcrumbProvider: (any BreadcrumbProviding)?
    /// Parameter-name hints drawn inline at call sites (see ``TextView/inlayHints``).
    public var inlayHintProvider: (any InlayHintProviding)?
    /// Optional host override for code folding descriptors.
    public var foldingProvider: (any FoldingProviding)?
    /// Usage and implementation counts shown above declarations (see ``TextView/codeVisionLenses``).
    public var codeVisionProvider: (any CodeVisionProviding)?
    public var symbolIndex: SymbolIndex?
    public var workspace: Workspace?
    /// Full-line inline completion (a local model), when the host provides one.
    public var inlineCompletionEngine: InlineCompletionEngine?
    /// Edit prediction (the next edit near the caret, from an AI model), when the host provides one.
    /// Off until ``EditorIntelligenceController/editPredictionSettings`` enables it.
    public var editPredictionEngine: EditPredictionEngine?
    /// The model behind inline assist (⌃↩: rewrite the selection from an instruction). Without
    /// one, the inline assist action does nothing.
    public var inlineAssistModel: (any AITextStreamingModel)?
    /// Backs ``EditorIntelligenceController/searchProject(_:in:matchWholeWord:useRegularExpression:)``.
    /// Defaults to a private instance when unset; inject a shared one to dedupe concurrent scans
    /// of the same root across multiple controllers.
    public var projectSearchEngine: ProjectSearchEngine?
    /// Backs Copy Reference in read-only command completion.
    public var symbolReferenceProvider: (any SymbolReferenceProviding)?

    public init(
        formattingProvider: (any FormattingProviding)? = nil,
        signatureHelpProvider: (any SignatureHelpProviding)? = nil,
        codeActionProvider: (any CodeActionProviding)? = nil,
        renameProvider: (any RenameProviding)? = nil,
        refactoringProvider: (any RefactoringProviding)? = nil,
        codeGenerationProvider: (any CodeGenerationProviding)? = nil,
        breadcrumbProvider: (any BreadcrumbProviding)? = nil,
        inlayHintProvider: (any InlayHintProviding)? = nil,
        foldingProvider: (any FoldingProviding)? = nil,
        codeVisionProvider: (any CodeVisionProviding)? = nil,
        symbolIndex: SymbolIndex? = nil,
        workspace: Workspace? = nil,
        projectSearchEngine: ProjectSearchEngine? = nil,
        symbolReferenceProvider: (any SymbolReferenceProviding)? = nil,
        inlineCompletionEngine: InlineCompletionEngine? = nil,
        editPredictionEngine: EditPredictionEngine? = nil,
        inlineAssistModel: (any AITextStreamingModel)? = nil
    ) {
        self.formattingProvider = formattingProvider
        self.signatureHelpProvider = signatureHelpProvider
        self.codeActionProvider = codeActionProvider
        self.renameProvider = renameProvider
        self.refactoringProvider = refactoringProvider
        self.codeGenerationProvider = codeGenerationProvider
        self.breadcrumbProvider = breadcrumbProvider
        self.inlayHintProvider = inlayHintProvider
        self.foldingProvider = foldingProvider
        self.codeVisionProvider = codeVisionProvider
        self.symbolIndex = symbolIndex
        self.workspace = workspace
        self.projectSearchEngine = projectSearchEngine
        self.symbolReferenceProvider = symbolReferenceProvider
        self.inlineCompletionEngine = inlineCompletionEngine
        self.editPredictionEngine = editPredictionEngine
        self.inlineAssistModel = inlineAssistModel
    }
}

/// Wires Editor Intelligence Platform services into a live `TextView`.
///
/// Owns the `PenumbraEditorAdapter`, mounts completion/hover/ghost-text UI, and drives
/// completion, hover, diagnostics, formatting, code actions, outline, breadcrumbs, and
/// workspace search from editor events.
@MainActor
public final class EditorIntelligenceController {
// swiftlint:disable:previous type_body_length
    public let adapter: EditorAdapter
    public let completionEngine: CompletionEngine
    public let hoverEngine: HoverEngine
    public let diagnosticEngine: DiagnosticEngine
    public let navigationEngine: NavigationEngine?

    public let breadcrumbBarView = BreadcrumbBarView()
    public let outlineSidebarView = OutlineSidebarView()
    public let codeActionView = CodeActionView()
    private let intentionBulb = IntentionBulbButton()
    private var intentionBulbTask: Task<Void, Never>?
    private var intentionBulbKind: CodeActionBulb = .none
    private var intentionBulbOffset = 0
    /// Targets of a ⌘-click that resolved to more than one location, shown next to the click.
    public let navigationChoicesView = NavigationChoicesView()
    private var navigationChoices: [Location] = []
    public let workspaceSearchPanelView = WorkspaceSearchPanelView()

    /// Host-provided chrome for the workspace search panel (see `PaletteChromeTheme`).
    /// Setting it re-renders the panel, so assign again when the scheme changes.
    public var workspaceSearchTheme = PaletteChromeTheme() {
        didSet { workspaceSearchPanelView.chromeTheme = workspaceSearchTheme }
    }

    /// Host-provided chrome for the popups over the editor: completion and its documentation,
    /// hover, parameter hints, navigation choices, code actions and the inline completion chip.
    /// Assign again when the scheme changes.
    public var popupTheme = PaletteChromeTheme() {
        didSet {
            completionPanelView.chromeTheme = popupTheme
            completionDocumentationView.chromeTheme = popupTheme
            hoverWindowView.chromeTheme = popupTheme
            parameterHintsView.chromeTheme = popupTheme
            navigationChoicesView.chromeTheme = popupTheme
            codeActionView.chromeTheme = popupTheme
            inlineChipView.chromeTheme = popupTheme
            editPredictionPreviewView.chromeTheme = popupTheme
            inlineAssistController?.bar.chromeTheme = popupTheme
        }
    }

    private weak var textView: TextView?
    private var eventTask: Task<Void, Never>?
    private var hoverTask: Task<Void, Never>?
    /// The chip the pointer rests on, and the popup for it. A chip's tooltip is the hint's own text, which a
    /// provider may resolve lazily, so it has its own path next to the text hover.
    private var inlayHoverAnchor: Int?
    private var isInlayPartCursorShown = false
    private var inlayHoverTask: Task<Void, Never>?
    private var isInlayHoverVisible = false
    /// Shows the selected completion item's documentation next to the popup, resolved through
    /// the hover engine after a short pause on the selection. The popup never waits for it.
    public var showsCompletionDocumentation = true
    private var completionTask: Task<Void, Never>?
    private var signatureHelpTask: Task<Void, Never>?
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var outline: OutlineController!
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var breadcrumbs: BreadcrumbController!
    private var jumpToDefinitionController: JumpToDefinitionController?

    private let formattingProvider: (any FormattingProviding)?
    private let signatureHelpProvider: (any SignatureHelpProviding)?
    private let codeActionProvider: (any CodeActionProviding)?
    private let renameProvider: (any RenameProviding)?
    private let refactoringProvider: (any RefactoringProviding)?
    private let codeGenerationProvider: (any CodeGenerationProviding)?
    private let inlayHints: InlayHintController
    private let codeVision: CodeVisionRefreshController
    /// Whether lenses are shown. Off clears them; hosts flip it from a preference.
    /// Stored in ``CodeVisionRefreshController``; this stays as the host-facing spelling.
    public var codeVisionEnabled: Bool {
        get { codeVision.isEnabled }
        set { codeVision.isEnabled = newValue }
    }
    /// Identifies which labels the host asked the provider for. Stored in ``CodeVisionRefreshController``;
    /// this stays as the host-facing spelling.
    public var codeVisionConfiguration: String {
        get { codeVision.configuration }
        set { codeVision.configuration = newValue }
    }
    /// Called when a lens label is clicked and the controller has no action of its own for it.
    /// Usage counts open Find Usages and implementation counts go to the implementations.
    /// Stored in ``CodeVisionRefreshController``; this stays as the host-facing spelling.
    public var onCodeVisionClick: ((CodeVisionEntry, Int) -> Void)? {
        get { codeVision.onUnknownClick }
        set { codeVision.onUnknownClick = newValue }
    }
    /// Called when a code action that carries a ``CodeActionCommand`` is chosen, after its edits (if
    /// any) were applied: the host does what the command names (Run, Debug…).
    public var onCodeActionCommand: ((CodeActionCommand) -> Void)?
    /// Called when a hover window's action button is pressed: the host does what the action names.
    public var onHoverAction: ((HoverAction) -> Void)?
    /// Turns a diagnostic's `(source, code)` into a readable name the hover shows before the
    /// source (an inspection's title for its rule code). `nil` result shows the source alone.
    public var diagnosticTitleProvider: ((_ source: String, _ code: String) -> String?)?
    /// Whether hints are shown. Off clears them; hosts flip it from a preference.
    /// Stored in ``InlayHintController``; this stays as the host-facing spelling.
    public var inlayHintsEnabled: Bool {
        get { inlayHints.isEnabled }
        set { inlayHints.isEnabled = newValue }
    }
    private let symbolIndex: SymbolIndex?
    private let symbolReferenceProvider: (any SymbolReferenceProviding)?
    private let workspace: Workspace?
    private let workspaceSearchEngine = WorkspaceSearchEngine()
    private let projectSearchEngine: ProjectSearchEngine

    private let overlayContainer = IntelligenceOverlayView()
    private let completionPanelView: CompletionPanelView
    private let hoverWindowView: HoverWindowView
    /// Documentation for the selected completion item, beside the completion popup.
    private let completionDocumentationView: HoverWindowView
    private var completionDocumentationTask: Task<Void, Never>?
    private var completionDocumentationKey: String?
    private let inlineChipView = InlineCompletionChipView()
    private let inlineLinesView = InlineCompletionLinesView()
    /// The first line of a suggestion on an empty line: that line has no text fragment to draw it in.
    private let inlineFirstLineView = InlineCompletionLinesView()
    private var inlineChipTask: Task<Void, Never>?
    /// Full-line inline completion, owned here and driven from typing/key events.
    /// Assigned at the end of `init`, once `self` can be captured by its host closures.
    private(set) var inlineController: InlineCompletionController! // swiftlint:disable:this implicitly_unwrapped_optional
    private(set) var editPredictionController: EditPredictionController! // swiftlint:disable:this implicitly_unwrapped_optional
    private(set) var inlineAssistController: InlineAssistController! // swiftlint:disable:this implicitly_unwrapped_optional
    private let editPredictionPreviewView = EditPredictionPreviewView()
    /// Where the inline assist bar is anchored (the start of the selection it rewrites).
    private var inlineAssistAnchor = 0
    /// The popup item that mirrors the current inline suggestion (sync mode), if any.
    private var syncedInlineItemID: UUID?
    private let parameterHintsView: ParameterHintsView

    /// Items currently shown, filtered and ranked for the live prefix.
    private var completionItems: [CompletionItem] = []
    /// Everything the providers returned for the current session, re-filtered locally on each
    /// keystroke so the list reacts instantly while a fresh request runs.
    private var unfilteredCompletionItems: [CompletionItem] = []
    private var selectedCompletionIndex = 0
    private var isCompletionVisible = false
    private var currentReplacementRange: EditorIntelligence.TextRange?
    /// UTF-16 offset where the identifier being completed starts.
    private var completionAnchor: Int?
    /// 0 while typing, 1 for the first explicit completion, 2 after a noticeable repeated one.
    private var completionInvocationCount = 1
    private var completionMode: CompletionMode = .basic
    private var completionShownAt: Date?
    private var completionPainted = false
    private var frozenCompletionKeys: [String] = []
    private var frozenPrefix: String?
    private var completionGeneration = 0
    /// The document the open popup, or the request in flight, belongs to. A pane host swaps documents in
    /// one `TextView` (a tab switch is `setState`), so the view alone cannot say the popup is for another file.
    private var completionDocumentID: DocumentID?
    /// ``CompletionLatencyTrace`` bookkeeping: when the typing observer last ran, and the newest request that reached the screen.
    private var traceTypedAt: UInt64?
    private var traceRefilteredAt: UInt64?
    private var traceLastPresented = 0
    private var completionAdvertisement: String?
    private var completionIsComputing = false
    private var completionEmptyText: String?
    private var completionHoldTask: Task<Void, Never>?
    private var pendingCompletionUpdate: CompletionUpdate?
    private var resizeObserver: NSObjectProtocol?
    private var completionWindowFrame: NSRect?
    /// The session was opened explicitly (Ctrl+Space) or the user moved the selection, so the
    /// selected item may be committed by `.`, `(` or `;`.
    private var isCompletionSelectionExplicit = false
    private var liveDocumentVersion = 0
    /// Shared reader for the current `textView.contentGeneration` so consecutive intelligence
    /// requests on unchanged piece-tree text reuse one materialized copy (SP-14).
    private var cachedLiveRangeReader: (generation: UInt64, reader: TextRangeReader)?
    private var emptyCompletionHintTask: Task<Void, Never>?
    /// Command completion settings, shared with the registered command provider.
    public let commandCompletionSettingsBox = CommandCompletionSettingsBox()
    public var commandCompletionSettings: CommandCompletionSettings {
        get { commandCompletionSettingsBox.settings }
        set { commandCompletionSettingsBox.settings = newValue }
    }
    /// The active command session: where the trigger dots start, and how it was opened.
    private var commandSession: (triggerStart: Int, mode: CompletionContext.CommandMode)?
    /// Filter text typed virtually in a read-only file (the buffer never changes).
    private var readOnlyFilter: String?
    /// Tab, Space, or Enter was pressed on `expr.key` and completion was asked for templates only.
    private var postfixExpansionRequest: PostfixExpansionRequest?

    private struct PostfixExpansionRequest {
        var generation: Int
        var key: PostfixExpansionKey
        var word: String
        var caret: Int
    }
    private var windowObserver: NSObjectProtocol?
    private var latestDiagnostics: [Diagnostic] = []
    private var mouseHoverTask: Task<Void, Never>?
    /// What the mouse is over (an identifier or a diagnostic's range) while a tooltip is pending
    /// or showing for it.
    private var mouseHoverTarget: NSRange?
    private var isMouseHoverVisible = false
    private var refactoringPreviewTask: Task<Void, Never>?
    private var diagnosticsTask: Task<Void, Never>?
    // swiftlint:disable:next large_tuple
    private var transientDiagnostic: (diagnostic: Diagnostic, generation: UInt64, documentID: DocumentID)?
    private let forwardingDelegateBox: EditorIntelligenceForwardingDelegate

    /// Create a controller that connects EIP services to a text view.
    ///
    /// Pass an existing ``EditorAdapter`` (e.g. ``PenumbraWorkbenchEditorAdapter``) when the host
    /// already bridges documents with stable IDs. When `adapter` is nil, a per-view
    /// ``PenumbraEditorAdapter`` is created.
    public init(
    // swiftlint:disable:previous function_body_length
        textView: TextView,
        context: EditorContext = EditorContext(),
        adapter: EditorAdapter? = nil,
        completionEngine: CompletionEngine,
        hoverEngine: HoverEngine,
        diagnosticEngine: DiagnosticEngine,
        navigationEngine: NavigationEngine? = nil,
        services: EditorIntelligenceServices = EditorIntelligenceServices(),
        forwardingDelegate: TextViewDelegate? = nil
    ) {
        self.textView = textView
        self.completionEngine = completionEngine
        self.hoverEngine = hoverEngine
        self.diagnosticEngine = diagnosticEngine
        self.navigationEngine = navigationEngine
        self.formattingProvider = services.formattingProvider
        self.signatureHelpProvider = services.signatureHelpProvider
        self.codeActionProvider = services.codeActionProvider
        self.renameProvider = services.renameProvider
        self.refactoringProvider = services.refactoringProvider
        self.codeGenerationProvider = services.codeGenerationProvider
        self.inlayHints = InlayHintController(textView: textView, provider: services.inlayHintProvider)
        self.codeVision = CodeVisionRefreshController(textView: textView, provider: services.codeVisionProvider)
        self.symbolIndex = services.symbolIndex
        self.symbolReferenceProvider = services.symbolReferenceProvider
        self.workspace = services.workspace
        self.projectSearchEngine = services.projectSearchEngine ?? ProjectSearchEngine()

        let placeholderRange = EditorIntelligence.TextRange(
            start: TextPosition(line: 0, column: 0, utf16Offset: 0),
            end: TextPosition(line: 0, column: 0, utf16Offset: 0)
        )
        completionPanelView = CompletionPanelView(
            model: CompletionPanelModel(items: [], replacementRange: placeholderRange)
        )
        hoverWindowView = HoverWindowView(
            model: HoverWindowModel(contents: "", anchorRange: placeholderRange)
        )
        completionDocumentationView = HoverWindowView(
            model: HoverWindowModel(contents: "", anchorRange: placeholderRange)
        )
        parameterHintsView = ParameterHintsView(
            model: ParameterHintsModel(signatures: [])
        )
        let forwarding = EditorIntelligenceForwardingDelegate(userDelegate: forwardingDelegate)
        forwardingDelegateBox = forwarding

        if let adapter {
            self.adapter = adapter
        } else {
            let penumbraAdapter = PenumbraEditorAdapter(textView: textView, context: context)
            penumbraAdapter.forwardingDelegate = forwarding
            self.adapter = penumbraAdapter
        }

        inlineController = InlineCompletionController(host: InlineCompletionController.Host(
            textView: { [weak self] in self?.textView },
            document: { [weak self] in self?.makeLiveDocument() },
            popupVisible: { [weak self] in self?.isCompletionVisible ?? false }
        ))
        inlineController.engine = services.inlineCompletionEngine
        editPredictionController = EditPredictionController(host: EditPredictionController.Host(
            textView: { [weak self] in self?.textView },
            document: { [weak self] in self?.makeLiveDocument() },
            popupVisible: { [weak self] in self?.isCompletionVisible ?? false },
            inlineSuggestionVisible: { [weak self] in self?.inlineController.isVisible ?? false },
            showGhostText: { [weak self] text, anchor in
                self?.inlineController.show(InlineSuggestion(text: text), at: anchor)
            }
        ))
        editPredictionController.engine = services.editPredictionEngine
        inlineAssistController = InlineAssistController(host: InlineAssistController.Host(
            textView: { [weak self] in self?.textView },
            filePath: { [weak self] in
                self?.adapter.currentDocument.map { $0.url?.path ?? $0.displayName }
            },
            languageID: { [weak self] in self?.adapter.currentDocument?.languageIdentifier },
            present: { [weak self] bar, location in self?.presentInlineAssistBar(bar, near: location) }
        ))
        inlineAssistController.model = services.inlineAssistModel
        wireInlineCallbacks()
        // Built after `self.adapter` resolves to the passed adapter or the default
        // `PenumbraEditorAdapter`, so adapter-less hosts (and tests) get the same fallback
        // the controller always had.
        outline = OutlineController(
            adapter: self.adapter,
            symbolIndex: services.symbolIndex,
            outlineSidebarView: outlineSidebarView
        )
        breadcrumbs = BreadcrumbController(
            textView: textView,
            adapter: self.adapter,
            symbolIndex: services.symbolIndex,
            provider: services.breadcrumbProvider
        )
        wireOutlineCallbacks()

        wireTextViewObservers(textView: textView)
        wireWindowObservers()
        let previousActionHandler = textView.editorActionHandler
        wireEditorActionHandler(textView: textView, previousActionHandler: previousActionHandler)
        forwarding.attach(controller: self)
        textView.inlayHintPartClickHandler = { [weak self] hint, part in self?.followInlayHintPart(part, of: hint) ?? false }
        startObservingEvents()
        wireJumpToDefinition(textView: textView)

        wirePanelCallbacks(services: services)
    }

    /// Wires jump-to-definition when a navigation engine is available.
    private func wireJumpToDefinition(textView: TextView) {
        if let navigationEngine {
            let jump = JumpToDefinitionController(textView: textView, adapter: self.adapter, navigationEngine: navigationEngine)
            jump.onOpenInOtherDocument = { [weak self] location in
                self?.onOpenLocationInOtherDocument?(location) ?? false
            }
            jump.onPresentChoicesAtClick = { [weak self] _, locations, identifier, name in
                self?.showNavigationChoices(locations, anchor: identifier, name: name)
            }
            jump.onPresentChoices = { [weak self] kind, locations in
                guard let self else {
                    return
                }
                if let onPresentNavigationChoices = self.onPresentNavigationChoices {
                    onPresentNavigationChoices(kind, locations)
                } else if let first = locations.first {
                    self.focus(first)
                }
            }
            jumpToDefinitionController = jump
        }
    }

    /// Registers command completion and wires the completion panel and hover actions.
    private func wirePanelCallbacks(services: EditorIntelligenceServices) {
        let commandProvider = EditorCommandCompletionProvider(
            refactoringProvider: services.refactoringProvider,
            codeActionProvider: services.codeActionProvider,
            codeGenerationProvider: services.codeGenerationProvider,
            settingsBox: commandCompletionSettingsBox
        )
        Task { await completionEngine.registerProvider(commandProvider) }

        completionPanelView.onSelectRow = { [weak self] index in
            self?.selectCompletionRow(index)
        }
        hoverWindowView.onAction = { [weak self] action in
            self?.onHoverAction?(action)
        }
        completionPanelView.onAcceptRow = { [weak self] index in
            self?.acceptCompletionRow(index)
        }
    }

    /// Wires inline completion presentation and the document providers for inlay hints and code vision.
    private func wireInlineCallbacks() {
        inlineController.onPresentationChanged = { [weak self] in
            self?.updateInlineLinesView()
        }
        editPredictionController.onPresentationChanged = { [weak self] in
            self?.updateEditPredictionPreview()
        }
        inlayHints.makeDocument = { [weak self] in
            guard let self, let parts = self.liveDocumentParts() else {
                return nil
            }
            return await self.liveDocument(parts)
        }
        codeVision.makeDocument = inlayHints.makeDocument
        codeVision.navigate = { [weak self] kind, offset in
            self?.navigate(kind: kind, atUTF16Offset: offset) ?? false
        }
    }

    /// Wires breadcrumb publishing and the inline chip actions.
    private func wireOutlineCallbacks() {
        breadcrumbs.publish = { [weak self] in self?.publishBreadcrumbs($0) }
        inlineChipView.onChooseAcceptKey = { [weak self] key in
            self?.inlineController.settings.acceptKey = key
            self?.inlineSettingsChanged()
        }
        inlineChipView.onOpenSettings = { [weak self] in
            self?.onOpenInlineCompletionSettings?()
        }
    }

    /// Installs the overlay views and the key, typing, mouse, and caret observers on the text view.
    private func wireTextViewObservers(textView: TextView) {
        installOverlayViews(on: textView)
        configureAccessoryViews()
        textView.addKeyDownInterceptor { [weak self] event in
            self?.handleKeyDown(event) ?? false
        }
        textView.addTypingObserver { [weak self] event in
            self?.handleTypingEvent(event)
        }
        textView.addContentChangeObserver { [weak self] change in
            self?.editPredictionController.noteContentChange(change)
            self?.inlineAssistController.noteContentChange()
        }
        textView.addMouseMovedObserver { [weak self] event in
            self?.handleMouseMoved(event)
        }
        textView.onCaretRepositioningClick = { [weak self] in
            self?.hideNavigationChoices()
            guard let self, self.isCompletionVisible || self.completionAnchor != nil else {
                return
            }
            self.dismissCompletion()
        }
    }

    /// Watches window resign and resize to dismiss the completion popup and inline suggestions.
    private func wireWindowObservers() {
        windowObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: nil, queue: .main
        ) { [weak self] notification in
            // `Notification` isn't Sendable. Read the window identity on this queue and send only that.
            let resignedWindowID = (notification.object as? NSWindow).map(ObjectIdentifier.init)
            MainActor.assumeIsolated {
                guard let self, let resignedWindowID,
                      resignedWindowID == self.textView?.window.map(ObjectIdentifier.init) else { return }
                if self.isCompletionVisible {
                    self.dismissCompletion()
                }
                if self.inlineController.isVisible {
                    self.inlineController.dismiss(recordSuppression: false)
                }
            }
        }
        resizeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResizeNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let resizedWindowID = (notification.object as? NSWindow).map(ObjectIdentifier.init)
            MainActor.assumeIsolated {
                guard let self, let resizedWindowID,
                      resizedWindowID == self.textView?.window.map(ObjectIdentifier.init),
                      self.isCompletionVisible else { return }
                guard let frame = self.textView?.window?.frame else {
                    return
                }
                // Layout during scrolling can post this without the window frame changing. Only a
                // real frame change dismisses, whatever scrolling the resize itself caused.
                guard frame != self.completionWindowFrame else {
                    return
                }
                self.completionWindowFrame = frame
                self.dismissCompletion()
            }
        }
    }

    /// Chains the controller’s editor actions in front of the previous handler.
    private func wireEditorActionHandler(textView: TextView, previousActionHandler: ((EditorActionID) -> Bool)?) {
        textView.editorActionHandler = { [weak self] action in
            if self?.handleEditorAction(action) == true {
                return true
            }
            return previousActionHandler?(action) ?? false
        }
    }

    /// Invoked with the request kind and the candidates when "Go to Definition/Implementation"
    /// resolves to more than one location. Wire this to a picker (e.g.
    /// `CommandPaletteController.presentList`, titled by `kind`); if unset, the first location is
    /// used.
    public var onPresentNavigationChoices: ((NavigationKind, [Location]) -> Void)?
    /// Invoked when a manual navigation request starts searching, with a closure that cancels it.
    /// Long searches (Find Usages) let a host show progress and a cancel button.
    public var onNavigationSearchStarted: ((NavigationKind, _ cancel: @escaping () -> Void) -> Void)?
    /// Invoked when that search finishes or is cancelled, before any result is presented.
    public var onNavigationSearchFinished: ((NavigationKind) -> Void)?
    /// Invoked when a navigation target is in a different document (`Location.url` set and
    /// different). Return `true` if the host opened it; otherwise the target is focused in the
    /// current text view.
    public var onOpenLocationInOtherDocument: ((Location) -> Bool)?
    /// Invoked for `.findInFiles` / ⌘⇧F. Present your own UI here (a dedicated panel, a sheet…)
    /// and call ``searchProject(_:in:matchWholeWord:useRegularExpression:)`` to run it; return
    /// `true` once handled. Left `nil`, the action falls through to the command palette's own
    /// `.findInFiles` handling instead.
    public var onRequestProjectSearch: (() -> Bool)?
    /// Invoked for `.typeHierarchy` (⌃H in the IntelliJ keymap). The host resolves the type at the
    /// caret and shows its hierarchy; return `true` once handled. Left `nil`, the action is not
    /// handled.
    public var onRequestTypeHierarchy: (() -> Bool)?
    /// Invoked for `.methodHierarchy` (⇧⌘H in the IntelliJ keymap), like ``onRequestTypeHierarchy``.
    public var onRequestMethodHierarchy: (() -> Bool)?
    /// Invoked for `.callHierarchy` (⌃⌥H in the IntelliJ keymap), like ``onRequestTypeHierarchy``.
    public var onRequestCallHierarchy: (() -> Bool)?
    /// Invoked whenever enclosing-symbol breadcrumbs are recomputed. Hosts that render their own
    /// trail (rather than ``breadcrumbBarView``) should assign this and ignore the AppKit bar.
    public var onBreadcrumbsUpdated: (([BreadcrumbSegment]) -> Void)?
    /// Invoked on the main actor after each diagnostics refresh with the active document's report,
    /// so a host can list problems (e.g. a Problems panel). Only the latest refresh is delivered:
    /// a refresh superseded by a newer one is cancelled and never reported.
    public var onDiagnosticsUpdated: ((DiagnosticReport) -> Void)?

    // MARK: - Tooltips

    /// How long the pointer (or the caret) rests before a tooltip or documentation popup appears,
    /// in seconds. IntelliJ's "Tooltip delay".
    public var tooltipDelay: TimeInterval = 0.5
    /// Show the documentation of the symbol under the pointer once it rests (IntelliJ's "Show
    /// quick documentation on hover"). Off by default.
    public var showsDocumentationOnMouseHover = false
    /// Postfix expansion when the completion popup is closed. The language host fills the key set.
    public var postfixExpansionSettings = PostfixExpansionSettings.standard
    /// Full-line inline completion settings. The host flips these from its preferences.
    public var inlineCompletionSettings: InlineCompletionSettings {
        get { inlineController.settings }
        set { inlineController.settings = newValue }
    }
    /// Called when the inline settings change through the hover chip (the accept key).
    public var onInlineCompletionSettingsChanged: ((InlineCompletionSettings) -> Void)?
    /// Opens the host's Full Line settings (the hover chip's ⋯ button).
    public var onOpenInlineCompletionSettings: (() -> Void)?
    /// Whether a ghost suggestion is on screen (tests).
    public var hasInlineSuggestion: Bool { inlineController.isVisible }
    /// Edit prediction settings. The host flips these from its preferences.
    public var editPredictionSettings: EditPredictionSettings {
        get { editPredictionController.settings }
        set { editPredictionController.settings = newValue }
    }
    /// Replaces the edit prediction engine (the host's model choice changed). `nil` turns predictions off.
    public var editPredictionEngine: EditPredictionEngine? {
        get { editPredictionController.engine }
        set {
            editPredictionController.cancel()
            editPredictionController.engine = newValue
        }
    }
    /// Replaces the inline assist model. `nil` turns the ⌃↩ action off.
    public var inlineAssistModel: (any AITextStreamingModel)? {
        get { inlineAssistController.model }
        set { inlineAssistController.model = newValue }
    }
    /// Whether a predicted edit away from the caret is on screen (tests).
    public var hasEditPrediction: Bool { editPredictionController.isVisible }
    /// Whether the inline assist bar is open (tests).
    public var isInlineAssistActive: Bool { inlineAssistController.isActive }
    /// The first ghost line on screen (tests).
    public var inlineSuggestionFirstLine: String? { inlineController.visibleFirstLine }

    private func inlineSettingsChanged() {
        onInlineCompletionSettingsChanged?(inlineController.settings)
    }
    /// Show the message of a diagnostic when the pointer rests on its squiggle.
    public var showsDiagnosticTooltips = true

    // MARK: - In-place refactoring

    /// When `true`, rename and the extract refactorings mark the code they will change in the
    /// editor while the name is typed, and a plan that needs no judgment (nothing ambiguous,
    /// read-only or warned about) is applied straight away instead of being previewed first.
    /// When `false`, every plan goes through the host's preview. IntelliJ's "Enable in-place mode".
    public var appliesRefactoringsInPlace = false
    /// Called after a refactoring was applied without a preview, so the host can refresh what
    /// the edit touched (a file tree, version-control status).
    public var onWorkspaceEditApplied: ((WorkspaceEditApplyResult) -> Void)?
    /// When `true`, Inline Variable shows the plan's preview before changing anything; when
    /// `false` a plan that needs no judgment is applied straight away (IntelliJ's "Display a
    /// confirmation dialog for Inline local variable").
    public var confirmsInlineVariable = true

    // MARK: - Rename

    /// Asks the user for the new name of `target` (an inline prompt near the caret). Call
    /// `completion` once with the entered name, or `nil` when cancelled. `target.validate` checks
    /// a candidate name as the user types. Left `nil`, rename shows a hint and does nothing.
    public var onRequestRename: ((_ target: RenameTarget, _ completion: @escaping (String?) -> Void) -> Void)?
    /// Whether the rename being planned also renames the old name inside comments and strings. The host sets it
    /// from its prompt before calling the completion of ``onRequestRename``; providers that cannot do it ignore it.
    public var renameIncludesTextOccurrences = false
    /// Shows the preview of `plan` (changes grouped by file, ambiguous entries unchecked…). The
    /// host calls `apply` with the ``WorkspaceEdit`` the user confirmed (usually
    /// ``WorkspaceEditPlan/workspaceEdit(including:)``) and gets the outcome back. `apply` runs
    /// ``onApplyWorkspaceEdit``, or, when that is unset, edits only the current document.
    public var onPresentRenamePlan: ((_ plan: RenamePlan, _ apply: @escaping (WorkspaceEdit) async -> WorkspaceEditApplyResult) -> Void)?
    /// Same as ``onPresentRenamePlan`` for non-rename workspace edit plans.
    public var onPresentWorkspaceEditPlan: ((_ plan: WorkspaceEditPlan,
        _ apply: @escaping (WorkspaceEdit) async -> WorkspaceEditApplyResult) -> Void)?
    /// Applies a workspace edit that touches files beyond the current text view (open documents
    /// and files on disk). Without it, only edits to the current document are applied.
    public var onApplyWorkspaceEdit: ((WorkspaceEdit) async -> WorkspaceEditApplyResult)?
    /// Told why a rename couldn't proceed (the provider's blocking error, or a failure). Left
    /// `nil`, the message is shown as a short hint at the caret.
    public var onRenameFailed: ((String) -> Void)?
    /// Name prompt for refactorings that need a new identifier. Pass the suggested name and a
    /// validate closure; call `completion` once with the entered name or `nil` when cancelled.
    public var onRequestRefactoringName: ((
        _ title: String, _ suggestedName: String, _ validate: @escaping @Sendable (String) -> String?,
        _ completion: @escaping (String?) -> Void
    ) -> Void)?
    /// Multi-field prompt for refactorings whose ``RefactoringDescriptor/parameterKeys`` are not
    /// the single `name` key (e.g. Change Method Signature). Call `completion` with the entered
    /// values, or `nil` when cancelled.
    public var onRequestRefactoringParameters: ((
        _ descriptor: RefactoringDescriptor, _ completion: @escaping ([String: String]?) -> Void
    ) -> Void)?

    /// Asks the host which member to generate and from which fields. Call `completion` once with
    /// the choice, or `nil` when cancelled. Left `nil`, Generate shows a hint and does nothing.
    public var onRequestGeneration: ((
        _ menu: CodeGenerationMenu, _ completion: @escaping (CodeGenerationChoice?) -> Void
    ) -> Void)?

    /// Lists refactorings available at the current selection.
    public func availableRefactorings() async -> [RefactoringDescriptor] {
        guard let refactoringProvider, let document = liveDocument() else {
            return []
        }
        let context = RefactoringContext(
            document: document,
            cursor: document.cursor,
            selection: document.selection,
            workspace: workspace,
            index: symbolIndex
        )
        return await refactoringProvider.availableRefactorings(context)
    }

    /// Runs a refactoring: optional name prompt → plan preview → apply.
    @discardableResult
    // swiftlint:disable:next cyclomatic_complexity function_body_length
    public func performRefactoring(_ id: RefactoringID) -> Bool {
        guard let refactoringProvider else {
            showTransientHint("Refactoring isn't available for this file")
            return true
        }
        guard let document = liveDocument() else {
            return false
        }
        let context = RefactoringContext(
            document: document,
            cursor: document.cursor,
            selection: document.selection,
            workspace: workspace,
            index: symbolIndex
        )
        Task { [weak self] in
            guard let self else {
                return
            }
            let available = await refactoringProvider.availableRefactorings(context)
            guard let descriptor = available.first(where: { $0.id == id }) else {
                self.showTransientHint("That refactoring isn't available here")
                return
            }
            if descriptor.parameterKeys == ["name"] {
                guard let prompt = self.onRequestRefactoringName else {
                    self.showTransientHint("Refactoring isn't set up in this app")
                    return
                }
                let suggested = descriptor.suggestedParameters["name"] ?? "result"
                if self.appliesRefactoringsInPlace, context.selection.range.start != context.selection.range.end,
                   let textView = self.textView {
                    self.highlightRefactoring([textView.selectedRange])
                }
                prompt(descriptor.title, suggested, RenameTarget.validateIdentifier) { [weak self] name in
                    self?.clearRefactoringPreview()
                    guard let self, let name else {
                        return
                    }
                    self.planRefactoring(
                        provider: refactoringProvider, context: context, id: id, parameters: ["name": name]
                    )
                }
            } else if descriptor.parameterKeys == ["targetPackage"] {
                guard let prompt = self.onRequestRefactoringName else {
                    self.showTransientHint("Refactoring isn't set up in this app")
                    return
                }
                let suggested = descriptor.suggestedParameters["targetPackage"] ?? ""
                prompt(descriptor.title, suggested, RenameTarget.validatePackageName) { [weak self] package in
                    guard let self else {
                        return
                    }
                    self.planRefactoring(
                        provider: refactoringProvider, context: context, id: id,
                        parameters: ["targetPackage": package ?? ""]
                    )
                }
            } else if descriptor.parameterKeys == ["targetClass"] {
                guard let prompt = self.onRequestRefactoringName else {
                    self.showTransientHint("Refactoring isn't set up in this app")
                    return
                }
                let suggested = descriptor.suggestedParameters["targetClass"] ?? ""
                prompt(descriptor.title, suggested, { name in
                    name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Enter a target class." : nil
                }) { [weak self] target in
                    guard let self else { return }
                    self.planRefactoring(
                        provider: refactoringProvider, context: context, id: id,
                        parameters: ["targetClass": target ?? ""]
                    )
                }
            } else if !descriptor.parameterKeys.isEmpty {
                guard let prompt = self.onRequestRefactoringParameters else {
                    self.showTransientHint("Refactoring isn't set up in this app")
                    return
                }
                prompt(descriptor) { [weak self] parameters in
                    guard let self, let parameters else {
                        return
                    }
                    self.planRefactoring(
                        provider: refactoringProvider, context: context, id: id, parameters: parameters
                    )
                }
            } else {
                self.planRefactoring(provider: refactoringProvider, context: context, id: id, parameters: [:])
            }
        }
        return true
    }

    /// Runs Generate…: the provider's options → the host's pick → one edit, applied without a
    /// preview (like IntelliJ), as a single undo step.
    @discardableResult
    public func generate() -> Bool {
        guard let codeGenerationProvider else {
            showTransientHint("Generate isn't available for this file")
            return true
        }
        guard let document = liveDocument() else {
            return false
        }
        Task { [weak self] in
            guard let self else {
                return
            }
            guard let menu = await codeGenerationProvider.generationMenu(self.refactoringContext(for: document)) else {
                self.showTransientHint("Nothing to generate here")
                return
            }
            guard let prompt = self.onRequestGeneration else {
                self.showTransientHint("Generate isn't set up in this app")
                return
            }
            prompt(menu) { [weak self] choice in
                guard let self, let choice else {
                    return
                }
                self.applyGeneration(choice, provider: codeGenerationProvider)
            }
        }
        return true
    }

    private func applyGeneration(_ choice: CodeGenerationChoice, provider: any CodeGenerationProviding) {
        // The buffer is read again: the caret and text are whatever the popup left behind.
        guard let document = liveDocument() else {
            return
        }
        let context = refactoringContext(for: document)
        Task { [weak self] in
            let plan = await provider.generate(choice.kind, fieldNames: choice.fieldNames, context: context)
            guard let self else {
                return
            }
            if let blocking = plan.blockingError {
                self.reportRenameFailure(blocking)
                return
            }
            guard !plan.entries.isEmpty else {
                self.reportRenameFailure("Nothing to generate")
                return
            }
            let result = await self.applyWorkspaceEdit(plan.workspaceEdit())
            if let failure = result.failures.values.first { self.reportRenameFailure(failure) }
        }
    }

    private func refactoringContext(for document: Document) -> RefactoringContext {
        RefactoringContext(
            document: document,
            cursor: document.cursor,
            selection: document.selection,
            workspace: workspace,
            index: symbolIndex
        )
    }

    private func planRefactoring(
        provider: any RefactoringProviding, context: RefactoringContext, id: RefactoringID, parameters: [String: String]
    ) {
        Task { [weak self] in
            let plan: WorkspaceEditPlan
            do {
                plan = try await provider.plan(id, context: context, parameters: parameters)
            } catch {
                self?.reportRenameFailure(error.localizedDescription)
                return
            }
            guard let self else {
                return
            }
            if let blocking = plan.blockingError {
                self.reportRenameFailure(blocking)
                return
            }
            guard !plan.entries.isEmpty || !plan.fileRenames.isEmpty || !plan.fileDeletions.isEmpty || !plan.fileCreations.isEmpty else {
                self.reportRenameFailure("Nothing to change")
                return
            }
            self.presentWorkspaceEditPlan(plan, appliesDirectly: self.appliesDirectly(id))
        }
    }

    /// Whether a plan for `id` skips the preview when it needs no judgment: the in-place
    /// refactorings (rename, extract) with in-place mode on, Inline Variable unless confirmed.
    private func appliesDirectly(_ id: RefactoringID) -> Bool {
        switch id {
        case .extractVariable, .extractField, .extractConstant, .extractMethod:
            return appliesRefactoringsInPlace
        case .inlineVariable:
            return !confirmsInlineVariable
        default:
            return false
        }
    }

    private func presentWorkspaceEditPlan(_ plan: WorkspaceEditPlan, appliesDirectly: Bool = false) {
        let apply: (WorkspaceEdit) async -> WorkspaceEditApplyResult = { [weak self] edit in
            guard let self else {
                return WorkspaceEditApplyResult()
            }
            return await self.applyWorkspaceEdit(edit)
        }
        if appliesDirectly, Self.needsNoJudgment(plan) {
            let edit = plan.workspaceEdit()
            Task { [weak self] in
                guard let self else {
                    return
                }
                let result = await apply(edit)
                if !result.failures.isEmpty {
                    self.reportRenameFailure(result.failures.values.sorted().joined(separator: "\n"))
                }
                self.onWorkspaceEditApplied?(result)
            }
            return
        }
        if let present = onPresentWorkspaceEditPlan {
            present(plan, apply)
        } else if let present = onPresentRenamePlan {
            present(plan, apply)
        } else {
            showTransientHint("Refactoring isn't set up in this app")
        }
    }

    /// A plan with nothing ambiguous, read-only, deleted or warned about has nothing for the user
    /// to decide in a preview.
    static func needsNoJudgment(_ plan: WorkspaceEditPlan) -> Bool {
        plan.warnings.isEmpty && plan.fileDeletions.isEmpty && plan.fileCreations.isEmpty
            && plan.entries.allSatisfy { !$0.isAmbiguous && !$0.isReadOnly && !$0.isTextOccurrence }
    }

    /// Marks `ranges` as the code a refactoring in progress will change.
    private func highlightRefactoring(_ ranges: [NSRange]) {
        guard let textView else {
            return
        }
        textView.emphasisManager.replaceEmphases(
            ranges.map { Emphasis(range: $0, style: .outline(color: .controlAccentColor, fill: true)) },
            for: EmphasisGroup.refactoring,
            color: .controlAccentColor
        )
    }

    private func clearRefactoringPreview() {
        refactoringPreviewTask?.cancel()
        refactoringPreviewTask = nil
        textView?.emphasisManager.removeEmphases(for: EmphasisGroup.refactoring)
    }

    /// While the new name is typed, shows every place in this document the rename will touch.
    /// The symbol itself is marked at once; the rest follows when the provider has planned a
    /// rename to a throwaway name.
    private func previewRename(provider: any RenameProviding, context: NavigationContext, target: RenameTarget) {
        guard let textView else {
            return
        }
        highlightRefactoring([TextEditApplicator.nsRange(for: target.range, in: textView)])
        refactoringPreviewTask?.cancel()
        let documentURL = (textView.documentURL ?? context.document.url)?.standardizedFileURL
        refactoringPreviewTask = Task { [weak self] in
            guard let plan = try? await provider.rename(context, to: target.currentName + "Renamed"),
                  plan.blockingError == nil, !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, let textView = self.textView, self.refactoringPreviewTask != nil else {
                    return
                }
                let ranges = plan.entries
                    .filter { $0.url.standardizedFileURL == documentURL }
                    .map { TextEditApplicator.nsRange(for: $0.range, in: textView) }
                if !ranges.isEmpty {
                    self.highlightRefactoring(ranges)
                }
            }
        }
    }

    /// A reference to the symbol at the caret (`pkg.Class#method(int)`), or `nil` when the
    /// language has no provider or the caret is not on a symbol.
    public func symbolReferenceAtCaret() async -> String? {
        guard let symbolReferenceProvider, let document = liveDocument() else {
            return nil
        }
        return await symbolReferenceProvider.symbolReference(for: document, at: document.cursor.position)
    }

    /// Copies a reference to the symbol at the caret to the pasteboard.
    @discardableResult
    public func copyReference() -> Bool {
        guard symbolReferenceProvider != nil else {
            showTransientHint("Copy Reference isn't available for this file")
            return true
        }
        Task { [weak self] in
            guard let reference = await self?.symbolReferenceAtCaret() else {
                self?.showTransientHint("No symbol to copy a reference to")
                return
            }
            await MainActor.run {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(reference, forType: .string)
                self?.showTransientHint("Copied \(reference)")
            }
        }
        return true
    }

    /// Runs rename at the caret: `prepareRename` → name prompt → `rename(to:)` → plan preview.
    /// Returns `false` when there is no document to rename in.
    @discardableResult
    public func rename() -> Bool {
        guard let renameProvider else {
            showTransientHint("Rename isn't available for this file")
            return true
        }
        guard let document = liveDocument() else {
            return false
        }
        let context = NavigationContext(
            document: document,
            cursor: document.cursor,
            selection: document.selection,
            trigger: .manual,
            kind: .definition
        )
        Task { [weak self] in
            guard let target = await renameProvider.prepareRename(context) else {
                self?.showTransientHint("Nothing to rename here")
                return
            }
            guard let self else {
                return
            }
            guard let onRequestRename = self.onRequestRename else {
                self.showTransientHint("Rename isn't set up in this app")
                return
            }
            if self.appliesRefactoringsInPlace {
                self.previewRename(provider: renameProvider, context: context, target: target)
            }
            onRequestRename(target) { [weak self] newName in
                self?.clearRefactoringPreview()
                guard let self, let newName, newName != target.currentName else {
                    return
                }
                self.planRename(provider: renameProvider, context: context, newName: newName)
            }
        }
        return true
    }

    private func planRename(provider: any RenameProviding, context: NavigationContext, newName: String) {
        Task { [weak self] in
            let plan: RenamePlan
            do {
                plan = try await provider.rename(
                    context, to: newName, options: RenameOptions(includesTextOccurrences: self?.renameIncludesTextOccurrences ?? false)
                )
            } catch {
                self?.reportRenameFailure(error.localizedDescription)
                return
            }
            guard let self else {
                return
            }
            if let blocking = plan.blockingError {
                self.reportRenameFailure(blocking)
                return
            }
            guard !plan.entries.isEmpty || !plan.fileRenames.isEmpty else {
                self.reportRenameFailure("Nothing to rename")
                return
            }
            self.presentWorkspaceEditPlan(plan, appliesDirectly: self.appliesRefactoringsInPlace)
        }
    }

    private func reportRenameFailure(_ message: String) {
        if let onRenameFailed {
            onRenameFailed(message)
        } else {
            showTransientHint(message)
        }
    }

    private func applyWorkspaceEdit(_ edit: WorkspaceEdit) async -> WorkspaceEditApplyResult {
        if let onApplyWorkspaceEdit {
            return await onApplyWorkspaceEdit(edit)
        }
        // No host applier: edit the current document only.
        guard let textView, let url = textView.documentURL else {
            return WorkspaceEditApplyResult(failures: [URL(fileURLWithPath: "/"): "No document to edit"])
        }
        var result = WorkspaceEditApplyResult()
        for changed in edit.affectedURLs {
            if changed.standardizedFileURL == url.standardizedFileURL {
                if TextEditApplicator.apply(edit.changes[changed] ?? [], in: textView) {
                    result.appliedFiles.append(changed)
                } else {
                    result.failures[changed] = TextEditApplicator.composingMessage
                }
            } else {
                result.failures[changed] = "Not open in this editor"
            }
        }
        return result
    }

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    private func handleEditorAction(_ action: EditorActionID) -> Bool {
        switch action {
        case .reformatCode:
            // A provider that doesn't handle this document (a Java formatter, in a Swift file)
            // leaves it to the editor's own re-indent.
            guard let formattingProvider, let document = adapter.currentDocument,
                  formattingProvider.supportsFormatting(document) else { return false }
            formatSelection()
            return true
        case .goToDefinition:
            return navigate(kind: .definition)
        case .goToImplementation:
            return navigate(kind: .implementation)
        case .goToSuperMethod:
            return navigate(kind: .superMethod)
        case .goToTypeDefinition:
            return navigate(kind: .typeDefinition)
        case .showSiblings:
            return navigate(kind: .siblings)
        case .findUsages:
            return navigate(kind: .references)
        case .acceptInlineProposal:
            guard inlineController.isVisible else {
                return editPredictionController.isVisible && editPredictionController.accept()
            }
            inlineController.acceptWhole()
            return true
        case .inlineAssist:
            return inlineAssistController.start()
        case .acceptInlineProposalWord:
            guard inlineController.isVisible else {
                return false
            }
            inlineController.acceptWord()
            return true
        case .acceptInlineProposalLine:
            guard inlineController.isVisible else {
                return false
            }
            inlineController.acceptLine()
            return true
        case .dismissInlineProposal:
            guard inlineController.isVisible else {
                return false
            }
            inlineController.dismiss(recordSuppression: true)
            return true
        case .applyInlayHint:
            // The hint the caret is at (in front of or behind its chip: both are its offset).
            guard let hint = hintAtCaret(), !hint.edits.isEmpty || hint.mayResolveEdits else {
                return false
            }
            Task { [weak self] in await self?.resolveAndAcceptInlayHint(hint) }
            return true
        case .followInlayHintLink:
            guard let hint = hintAtCaret(), let part = hint.parts.first else {
                return false
            }
            return followInlayHintPart(part, of: hint)
        case .triggerCompletion:
            triggerCompletion()
            return true
        case .insertLiveTemplate:
            beginExplicitCompletion(mode: .basic, filter: .templates)
            return true
        case .triggerSmartCompletion:
            triggerSmartCompletion()
            return true
        case .quickDocumentation:
            requestHover(trigger: .manual)
            return true
        case .showErrorDescription:
            showErrorDescription()
            return true
        case .showParameterInfo:
            guard signatureHelpProvider != nil else {
                return false
            }
            requestSignatureHelp(isManual: true)
            return true
        case .showContextActions:
            guard codeActionProvider != nil else {
                return false
            }
            requestCodeActions()
            return true
        case .optimizeImports:
            guard codeActionProvider != nil else {
                return false
            }
            Task { [weak self] in
                if await self?.organizeImports() == false {
                    self?.showTransientHint("Nothing to optimize")
                }
            }
            return true
        case .copyReference:
            return copyReference()
        case .rename:
            return rename()
        case .extractVariable:
            return performRefactoring(.extractVariable)
        case .extractField:
            return performRefactoring(.extractField)
        case .extractConstant:
            return performRefactoring(.extractConstant)
        case .extractMethod:
            return performRefactoring(.extractMethod)
        case .inlineVariable:
            return performRefactoring(.inlineVariable)
        case .inlineMethod:
            return performRefactoring(.inlineMethod)
        case .changeSignature:
            return performRefactoring(.changeSignature)
        case .encapsulateField:
            return performRefactoring(.encapsulateField)
        case .generateAccessors:
            return performRefactoring(.generateAccessors)
        case .generate:
            return generate()
        case .moveClass:
            return performRefactoring(.moveClass)
        case .extractInterface:
            return performRefactoring(.extractInterface)
        case .safeDelete:
            return performRefactoring(.safeDelete)
        case .pullUp:
            return performRefactoring(.pullUp)
        case .pushDown:
            return performRefactoring(.pushDown)
        case .moveMembers:
            return performRefactoring(.moveMembers)
        case .extractSuperclass:
            return performRefactoring(.extractSuperclass)
        case .renamePackage:
            return performRefactoring(.renamePackage)
        case .findInFiles:
            guard let onRequestProjectSearch else {
                return false
            }
            return onRequestProjectSearch()
        case .typeHierarchy:
            guard let onRequestTypeHierarchy else {
                return false
            }
            return onRequestTypeHierarchy()
        case .methodHierarchy:
            guard let onRequestMethodHierarchy else {
                return false
            }
            return onRequestMethodHierarchy()
        case .callHierarchy:
            guard let onRequestCallHierarchy else {
                return false
            }
            return onRequestCallHierarchy()
        default:
            return false
        }
    }

    /// Runs the navigation engine for `kind` at `utf16Offset` (the caret when `nil`) and focuses
    /// the result. Resolving at an offset leaves the caret where it is, as a gutter marker click should.
    @discardableResult
    // swiftlint:disable:next cyclomatic_complexity function_body_length
    public func navigate(kind: NavigationKind, atUTF16Offset utf16Offset: Int? = nil) -> Bool {
        guard let navigationEngine, let textView, let base = adapter.currentDocument else {
            return false
        }
        // The adapter snapshot lags the live buffer, and the caret to resolve is the one on screen.
        var utf16 = utf16Offset ?? textView.selectedRange.location
        // `widget|;` and `apply|(`: the caret is just past a name, so nothing is under it. IntelliJ
        // resolves the name that ends at the caret, so ask about its last character.
        if utf16Offset == nil, kind == .definition, utf16 > 0, utf16 <= textView.documentLength,
           let window = textView.text(in: NSRange(location: max(0, utf16 - 1), length: min(2, textView.documentLength - max(0, utf16 - 1)))) {
            let units = Array(window.utf16)
            let before = units[0]
            let after: unichar? = units.count > 1 ? units[1] : nil
            if NavigationSelfRedirect.isIdentifierCharacter(before), !(after.map(NavigationSelfRedirect.isIdentifierCharacter) ?? false) {
                utf16 -= 1
            }
        }
        let position = TextPosition(line: 0, column: utf16, utf16Offset: utf16)
        let cursor = Cursor(position: position)
        // The buffer is captured here and its string is built off the main actor (`textView.text`
        // copied the whole document on every navigation key). A result computed for this
        // generation is not applied to a buffer that has changed since (F24).
        let generation = textView.contentGeneration
        let export = textView.exportDocumentText()
        let documentURL = textView.documentURL ?? base.url
        let searchTask = Task { [weak self] in
            let text = await runDetached(priority: .userInitiated) { export.materializeUTF16Text() }
            guard !Task.isCancelled else {
                return
            }
            let document = Document(
                id: base.id,
                url: documentURL,
                displayName: base.displayName,
                contentSnapshot: TextSnapshot(version: base.version, text: text),
                selection: Selection(range: TextRange(start: position, end: position)),
                cursor: cursor,
                viewport: base.viewport,
                languageIdentifier: base.languageIdentifier
            )
            let context = NavigationContext(
                document: document,
                cursor: cursor,
                selection: document.selection,
                trigger: .manual,
                kind: kind
            )
            if kind == .references {
                var lastCount = 0
                for await partial in await navigationEngine.stream(context: context) {
                    guard !Task.isCancelled else { return }
                    let kept = partial.discardingTargets(in: self?.textView, changedSince: generation) ?? partial
                    let locations = kept.locations
                    guard !locations.isEmpty, locations.count != lastCount else { continue }
                    lastCount = locations.count
                    await MainActor.run {
                        guard let self, !Task.isCancelled, generation == self.textView?.contentGeneration else { return }
                        if let onPresentNavigationChoices = self.onPresentNavigationChoices {
                            onPresentNavigationChoices(kind, locations)
                        } else if locations.count == 1 {
                            self.focus(locations[0])
                        }
                    }
                }
                await MainActor.run {
                    guard let self, !Task.isCancelled else { return }
                    self.onNavigationSearchFinished?(kind)
                    if lastCount == 0 {
                        self.showTransientHint(Self.noResultText(for: kind, languageIdentifier: document.languageIdentifier))
                    }
                }
                return
            }
            let result = await navigationEngine.navigate(context: context)
            await MainActor.run {
                guard let self else {
                    return
                }
                self.onNavigationSearchFinished?(kind)
                if Task.isCancelled {
                    return
                }
                let kept = result?.discardingTargets(in: self.textView, changedSince: generation)
                // An answer for text that has since changed is dropped without a "no result" hint.
                if kept == nil, result != nil {
                    return
                }
                // A result that is the caret identifier itself shows usages instead
                // (`NavigationSelfRedirect`): focusing it would reselect the name and push
                // a no-op checkpoint. The rerun re-checks the generation and F24 rule.
                if kind == .definition, let kept, let textView = self.textView,
                   generation == textView.contentGeneration,
                   let identifier = NavigationSelfRedirect.identifierRange(at: utf16, in: text as NSString)
                       ?? (utf16 > 0 ? NavigationSelfRedirect.identifierRange(at: utf16 - 1, in: text as NSString) : nil),
                   NavigationSelfRedirect.selfLocation(in: kept, kind: kind, identifier: identifier, documentURL: documentURL) != nil {
                    self.navigate(kind: .references, atUTF16Offset: utf16)
                    return
                }
                switch kept {
                case .single(let location):
                    self.focus(location)
                case .multiple(let locations) where locations.count == 1:
                    self.focus(locations[0])
                case .multiple(let locations):
                    if let onPresentNavigationChoices = self.onPresentNavigationChoices {
                        onPresentNavigationChoices(kind, locations)
                    } else if let first = locations.first {
                        self.focus(first)
                    }
                case .none:
                    self.showTransientHint(Self.noResultText(for: kind, languageIdentifier: document.languageIdentifier))
                }
            }
        }
        onNavigationSearchStarted?(kind) { searchTask.cancel() }
        return true
    }

    private func focus(_ location: Location) {
        guard let textView else {
            return
        }
        if location.target != .source {
            _ = onOpenLocationInOtherDocument?(location)
            return
        }
        if let url = location.url, url != textView.documentURL,
           onOpenLocationInOtherDocument?(location) == true {
            return
        }
        textView.recordNavigationCheckpoint()
        let range = TextEditApplicator.nsRange(for: location.range, in: textView)
        textView.selectedRanges = [range]
        textView.scrollRangeToCenter(range)
    }

    deinit {
        if let windowObserver {
            NotificationCenter.default.removeObserver(windowObserver)
        }
        if let resizeObserver {
            NotificationCenter.default.removeObserver(resizeObserver)
        }
        completionHoldTask?.cancel()
        emptyCompletionHintTask?.cancel()
        eventTask?.cancel()
        hoverTask?.cancel()
        completionTask?.cancel()
        signatureHelpTask?.cancel()
    }

    // MARK: - Public API

    /// Manually trigger a completion request at the current cursor (Ctrl+Space). Invoking it
    /// again while the popup is open asks providers for a broader result, like IntelliJ's second
    /// Ctrl+Space (e.g. classes that aren't imported yet).
    public func triggerCompletion() {
        beginExplicitCompletion(mode: .basic)
    }

    /// Smart type completion (Ctrl+Shift+Space): only suggestions of the expected type.
    public func triggerSmartCompletion() {
        beginExplicitCompletion(mode: .smart)
    }

    private func beginExplicitCompletion(mode: CompletionMode, filter: CompletionContext.Filter = .all) {
        // Normal completion never opens in a read-only view; only the read-only command
        // mode (typing `.`) is available there.
        if let textView, !textView.isEditable {
            return
        }
        let noticeable = isCompletionVisible && completionMode == mode
            && completionShownAt.map { Date().timeIntervalSince($0) >= 0.3 } == true
        if completionMode != mode {
            frozenCompletionKeys = []
            frozenPrefix = nil
        }
        completionMode = mode
        completionInvocationCount = noticeable ? max(completionInvocationCount + 1, 2) : 1
        isCompletionSelectionExplicit = true
        requestCompletion(trigger: .manual, filter: filter)
    }

    /// Whether the completion popup is showing.
    public var isShowingCompletion: Bool {
        isCompletionVisible
    }

    /// The documentation shown beside the popup for the selected item, if any.
    public private(set) var completionDocumentation: String?

    /// Labels of the items currently shown in the completion popup, in display order.
    public var visibleCompletionItems: [CompletionItem] {
        isCompletionVisible ? completionItems : []
    }

    /// Where the completion popup is, in the text view's viewport coordinates (tests).
    var completionPanelFrameInViewport: CGRect? {
        guard isCompletionVisible, let textView, completionPanelView.superview === overlayContainer,
              overlayContainer.superview === textView, !overlayContainer.isHidden else { return nil }
        return textView.convert(completionPanelView.frame, from: overlayContainer)
    }

    /// Moves the popup's selection by `delta` rows, wrapping around (what ↑/↓ do).
    public func moveCompletionSelection(by delta: Int) {
        moveCompletionSelection(delta: delta)
    }

    /// The selected row of the completion popup.
    public var selectedCompletionItem: CompletionItem? {
        guard isCompletionVisible, completionItems.indices.contains(selectedCompletionIndex) else {
            return nil
        }
        return completionItems[selectedCompletionIndex]
    }

    /// Dismiss any visible completion UI.
    public func dismissCompletion() {
        hideCompletionPanel()
        completionTask?.cancel()
        Task { await completionEngine.cancel() }
    }

    /// Apply the currently selected completion item. `replacingIdentifier` (Tab) also replaces
    /// the rest of the identifier after the caret; otherwise (Enter) only the typed prefix is.
    public func acceptSelectedCompletion(replacingIdentifier: Bool = false) {
        guard isCompletionVisible, completionItems.indices.contains(selectedCompletionIndex) else {
            return
        }
        let item = completionItems[selectedCompletionIndex]
        hideCompletionPanel()
        if item.id == syncedInlineItemID {
            syncedInlineItemID = nil
            inlineController.acceptWhole()
            return
        }
        if inlineController.isVisible {
            inlineController.dismiss(recordSuppression: false)
        }
        applyCompletion(item, replacingIdentifier: replacingIdentifier)
    }

    /// Request hover information for the current cursor position.
    /// Shows hover information for the symbol at the caret. `trigger` is `.idle` for the popup
    /// that follows a resting caret (a provider may stay quiet then) and `.manual` for an explicit
    /// request such as Quick Documentation.
    public func requestHover(trigger: RequestTrigger = .manual) {
        hoverTask?.cancel()
        guard let parts = liveDocumentParts() else {
            guard let document = adapter.currentDocument else {
                return
            }
            startHover(for: document, trigger: trigger)
            return
        }
        // The caret is read now; the text is built off the main actor, so a hover on a large file
        // does not copy it here.
        hoverTask = Task { [weak self] in
            guard let self, let document = await self.liveDocument(parts) else {
                return
            }
            await self.runHover(for: document, trigger: trigger)
        }
    }

    private func startHover(for document: Document, trigger: RequestTrigger) {
        hoverTask = Task { [weak self] in
            await self?.runHover(for: document, trigger: trigger)
        }
    }

    private func runHover(for document: Document, trigger: RequestTrigger) async {
        let context = HoverContext(
            document: document,
            cursor: document.cursor,
            selection: document.selection,
            trigger: trigger
        )
        if let result = await hoverEngine.hover(context: context) {
            await MainActor.run {
                self.showHover(result, document: document)
            }
        }
    }

    /// Show a host diagnostic tied to this exact buffer, such as a failed execution.
    public func setTransientDiagnostic(_ diagnostic: Diagnostic?, for documentID: DocumentID? = nil) {
        guard let textView else {
            return
        }
        let previous = transientDiagnostic
        if previous == nil, diagnostic == nil {
            return
        }
        transientDiagnostic = diagnostic.flatMap { diagnostic in
            (documentID ?? adapter.currentDocument?.id).map { (diagnostic, textView.contentGeneration, $0) }
        }
        var markers = textView.diagnostics
        if let source = previous?.diagnostic.source { markers.removeAll { $0.source == source } }
        if let transientDiagnostic { markers.append(TextViewDiagnostic(transientDiagnostic.diagnostic, in: textView)) }
        if markers != textView.diagnostics { textView.diagnostics = markers }
        if let target = transientDiagnostic?.documentID ?? previous?.documentID, adapter.currentDocument?.id == target {
            refreshDiagnostics()
        }
    }

    /// Refresh diagnostics and apply squiggles to the text view.
    public func refreshDiagnostics() {
        guard let base = adapter.currentDocument, let textView else {
            return
        }
        // Diagnostics need the whole file, but file-backed snapshots bridge elided
        // (`text == nil`) so opening a file never pays its size: providers fed from the
        // snapshot alone all see an empty file and stay silent. Materialize once per debounced
        // refresh, off the main actor, keeping the snapshot's id, url and language.
        let generation = textView.contentGeneration
        let needsText = base.contentSnapshot.isElided
        diagnosticsTask?.cancel()
        diagnosticsTask = Task { [weak self, diagnosticEngine, weak textView] in
            let document: Document
            if needsText {
                guard let textView, let snapshot = await textView.materializedText(priority: .userInitiated),
                      snapshot.generation == generation else { return }
                let text = snapshot.text
                document = Document(
                    id: base.id,
                    url: base.url,
                    displayName: base.displayName,
                    contentSnapshot: TextSnapshot(version: base.version, text: text),
                    selection: base.selection,
                    cursor: base.cursor,
                    viewport: base.viewport,
                    languageIdentifier: base.languageIdentifier
                )
            } else {
                document = base
            }
            var report = await diagnosticEngine.diagnostics(for: document)
            guard !Task.isCancelled, let self, let textView = self.textView else {
                return
            }
            // The text moved while the providers worked: drop the report and keep the
            // edit-shifted markers, which still cover their original text.
            guard textView.contentGeneration == generation else {
                return
            }
            report = self.mergingTransientDiagnostic(into: report, generation: generation)
            let merged = Self.mergedDiagnostics(report: report, current: textView.diagnostics, in: textView)
            self.latestDiagnostics = report.diagnostics
            self.scheduleIntentionBulb()
            if merged.markers != textView.diagnostics {
                textView.diagnostics = merged.markers
            }
            // Problems gets the merged set: fresh diagnostics only, so the editor bucket
            // stops receiving stale positions. Stale sources keep their shifted squiggles
            // in the text view until their fresh results land.
            self.onDiagnosticsUpdated?(DiagnosticReport(
                documentID: report.documentID,
                diagnostics: merged.diagnostics,
                staleSources: report.staleSources
            ))
        }
    }

    /// Folds the transient diagnostic (one the providers have not seen yet) into the report
    /// when it still belongs to this generation, and forgets it otherwise.
    private func mergingTransientDiagnostic(into report: DiagnosticReport, generation: UInt64) -> DiagnosticReport {
        guard let transient = transientDiagnostic else {
            return report
        }
        if transient.generation == generation, transient.documentID == report.documentID {
            return DiagnosticReport(documentID: report.documentID,
                                    diagnostics: report.diagnostics + [transient.diagnostic],
                                    staleSources: report.staleSources)
        }
        transientDiagnostic = nil
        return report
    }

    /// Merge one report into the text view's (already edit-shifted) markers. Diagnostics of
    /// stale sources are the previous text's results, so the shifted markers win for those
    /// sources; every other source is taken from the report, reusing the current marker when
    /// the same problem covers the same range (a fresh result for unchanged text lands
    /// exactly on its shifted range). Order follows the current markers, so an identical
    /// report merges to an equal set and assigns nothing.
    private static func mergedDiagnostics(
        report: DiagnosticReport,
        current: [TextViewDiagnostic],
        in textView: TextView
    ) -> (diagnostics: [Diagnostic], markers: [TextViewDiagnostic]) {
        let fresh = report.diagnostics.filter { !report.staleSources.contains($0.source) }
        let converted = fresh.map { TextViewDiagnostic($0, in: textView) }
        var markers: [TextViewDiagnostic] = []
        markers.reserveCapacity(current.count + converted.count)
        var consumed = Set<Int>()
        for marker in current {
            if let source = marker.source, report.staleSources.contains(source) {
                markers.append(marker)
                continue
            }
            if let match = converted.indices.first(where: { index in
                !consumed.contains(index) && Self.sameProblem(current: marker, fresh: converted[index])
            }) {
                markers.append(marker)
                consumed.insert(match)
            }
        }
        for (index, marker) in converted.enumerated() where !consumed.contains(index) {
            markers.append(marker)
        }
        return (fresh, markers)
    }

    /// Identity for churn: a pure range shift of the same problem is not a change.
    private static func sameProblem(current: TextViewDiagnostic, fresh: TextViewDiagnostic) -> Bool {
        current.source == fresh.source
            && current.code == fresh.code
            && current.message == fresh.message
            && current.severity == fresh.severity
            && current.range == fresh.range
    }

    /// Format the entire document using the configured LSP formatting provider.
    public func formatDocument() {
        guard let document = liveDocument(), let formattingProvider, let textView else {
            return
        }
        // Edits are computed against this buffer state; typing meanwhile makes their ranges
        // stale, so applying them would garble the new text. Drop them instead — formatting
        // is idempotent, the user can re-invoke it. Same guard as the breadcrumb path.
        let generation = textView.contentGeneration
        Task { [weak textView] in
            let edits = await formattingProvider.formatDocument(document)
            await MainActor.run {
                guard let textView, textView.contentGeneration == generation else {
                    self.showTransientHint("Document changed — formatting skipped")
                    return
                }
                self.applyOrExplain(edits, in: textView)
            }
        }
    }

    /// Format the current selection using the configured formatting provider. With multiple
    /// selections active (multi-caret or block), every non-empty range is formatted individually
    /// and the results applied together. With nothing selected the whole document is formatted.
    public func formatSelection() {
        guard let document = liveDocument(), let formattingProvider, let textView else {
            formatDocument()
            return
        }
        let ranges = document.selection.allRanges.filter { $0.start != $0.end }
        guard !ranges.isEmpty else {
            formatDocument()
            return
        }
        let generation = textView.contentGeneration
        Task { [weak textView] in
            let edits = await formattingProvider.formatSelections(in: document, ranges: ranges)
            await MainActor.run {
                guard let textView, textView.contentGeneration == generation else {
                    self.showTransientHint("Document changed — formatting skipped")
                    return
                }
                self.applyOrExplain(edits, in: textView)
            }
        }
    }

    /// Request code actions at the current cursor and show the action panel.
    public func requestCodeActions() {
        guard let document = liveDocument(), let codeActionProvider, let textView else {
            return
        }
        // The panel anchors at the request-time selection; typing meanwhile moves it, so a
        // stale panel would point at the wrong code. Same generation guard as formatting.
        let generation = textView.contentGeneration
        Task { [weak textView] in
            let actions = await codeActionProvider.codeActions(
                for: document,
                at: document.cursor.position,
                diagnostics: latestDiagnostics
            )
            await MainActor.run {
                guard let textView, textView.contentGeneration == generation else {
                    return
                }
                guard !actions.isEmpty else {
                    self.hideCodeActions()
                    self.showTransientHint("No context actions available")
                    return
                }
                self.showCodeActions(actions, anchorRange: document.selection.range)
            }
        }
    }

    /// Applies the provider's organize-imports action (``CodeAction/organizeImportsKind``) to the
    /// current document. Returns `false` when there is no provider or nothing to organize.
    @discardableResult
    public func organizeImports() async -> Bool {
        await applyCodeAction(ofKind: CodeAction.organizeImportsKind)
    }

    /// Applies the edits of the first code action of `kind` offered at the caret to the live
    /// document, as one undo step. Returns `false` when there is no provider or no such action.
    ///
    /// The awaitable form of a code action, for a host that has to run it before something else
    /// (Umbra's actions on save): the buffer is left alone when it changed while the provider
    /// worked, so a result computed for old text is never applied to new text.
    @discardableResult
    public func applyCodeAction(ofKind kind: String, timeout: Duration? = nil) async -> Bool {
        guard let codeActionProvider, let textView, let document = liveDocument() else {
            return false
        }
        let generation = textView.contentGeneration
        let diagnostics = latestDiagnostics
        let actions: [CodeAction]?
        if let timeout {
            actions = await Self.within(timeout) {
                await codeActionProvider.codeActions(for: document, at: document.cursor.position, diagnostics: diagnostics)
            }
        } else {
            actions = await codeActionProvider.codeActions(for: document, at: document.cursor.position, diagnostics: diagnostics)
        }
        guard let actions, textView.contentGeneration == generation,
              let action = actions.first(where: { $0.kind == kind }), !action.edits.isEmpty
        else {
            return false
        }
        return TextEditApplicator.apply(action.edits, in: textView)
    }

    /// Formats the whole document with the configured formatter and waits for it. Returns whether
    /// the text changed. Nothing is applied when the buffer changed meanwhile or the formatter takes
    /// longer than `timeout`.
    @discardableResult
    public func formatDocumentForSave(timeout: Duration = .seconds(2)) async -> Bool {
        guard let document = liveDocument(), let formattingProvider, let textView else {
            return false
        }
        let generation = textView.contentGeneration
        guard let edits = await Self.within(timeout, { await formattingProvider.formatDocument(document) }),
              !edits.isEmpty, textView.contentGeneration == generation
        else {
            return false
        }
        return TextEditApplicator.apply(edits, in: textView)
    }

    /// Formats only `ranges` (UTF-16 ranges of the live text, such as the lines a change touched),
    /// each as a selection, and waits for it. Same guarantees as ``formatDocumentForSave(timeout:)``.
    @discardableResult
    public func formatRangesForSave(_ ranges: [NSRange], timeout: Duration = .seconds(2)) async -> Bool {
        guard !ranges.isEmpty, let document = liveDocument(), let formattingProvider, let textView else {
            return false
        }
        let generation = textView.contentGeneration
        let text = textView.text as NSString
        let selections = ranges.map { range -> EditorIntelligence.TextRange in
            EditorIntelligence.TextRange(
                start: Self.position(at: range.location, in: text),
                end: Self.position(at: NSMaxRange(range), in: text)
            )
        }
        guard let edits = await Self.within(timeout, {
            await formattingProvider.formatSelections(in: document, ranges: selections)
        }), !edits.isEmpty, textView.contentGeneration == generation else {
            return false
        }
        return TextEditApplicator.apply(edits, in: textView)
    }

    private static func position(at offset: Int, in text: NSString) -> TextPosition {
        let clamped = min(max(0, offset), text.length)
        var line = 0
        var lineStart = 0
        var index = 0
        while index < clamped {
            if text.character(at: index) == 0x0A {
                line += 1
                lineStart = index + 1
            }
            index += 1
        }
        return TextPosition(line: line, column: clamped - lineStart, utf16Offset: clamped)
    }

    /// Runs `work`, giving up (and cancelling it) after `limit`. `nil` means it gave up.
    private static func within<T: Sendable>(
        _ limit: Duration,
        _ work: @escaping @Sendable () async -> T
    ) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask { await work() }
            group.addTask {
                try? await Task.sleep(for: limit)
                return nil
            }
            if let first = await group.next() {
                group.cancelAll()
                return first
            }
            group.cancelAll()
            return nil
        }
    }

    /// What describes the document on screen apart from its text: the adapter's snapshot lags the
    /// live buffer, so code actions get the live caret with its real line and column, taken from the
    /// line index (cheap, main actor) while the text is built where it suits the caller.
    private struct LiveDocumentParts {
        let base: Document
        let url: URL?
        let selection: Selection
        let cursor: Cursor
        /// The buffer's `contentGeneration` the parts were read at.
        let generation: UInt64
        let bufferIdentity: ObjectIdentifier
    }

    private func liveDocumentParts(caretAt overrideOffset: Int? = nil) -> LiveDocumentParts? {
        guard let textView else {
            return nil
        }
        let baseDocument: Document?
        if let documentID = textView.intelligenceDocumentID {
            baseDocument = adapter.document(withID: documentID)
        } else {
            baseDocument = adapter.currentDocument
        }
        guard let base = baseDocument else {
            return nil
        }
        let length = textView.documentLength
        // Line and column come from the line index, as in `buildLiveDocument`. Counting line breaks
        // in a copy of the text before the caret made every call O(document) per position.
        func position(_ offset: Int) -> TextPosition {
            livePosition(at: min(max(0, offset), length), in: textView)
        }
        func range(_ selected: NSRange) -> EditorIntelligence.TextRange {
            EditorIntelligence.TextRange(start: position(selected.location), end: position(selected.location + selected.length))
        }
        let selected = overrideOffset.map { [NSRange(location: min(max(0, $0), length), length: 0)] } ?? textView.selectedRanges
        let caret = position(overrideOffset ?? textView.selectedRange.location)
        return LiveDocumentParts(
            base: base,
            url: textView.documentURL ?? base.url,
            selection: Selection(
                range: range(selected.first ?? textView.selectedRange),
                additionalRanges: selected.dropFirst().map(range)
            ),
            cursor: Cursor(position: caret),
            generation: textView.contentGeneration,
            bufferIdentity: textView.stringViewObjectIdentifier
        )
    }

    private func composeLiveDocument(
        _ parts: LiveDocumentParts,
        text: String,
        formattingStyle: DocumentFormattingStyle? = nil
    ) -> Document {
        Document(
            id: parts.base.id,
            url: parts.url,
            displayName: parts.base.displayName,
            contentSnapshot: TextSnapshot(version: parts.base.version, text: text),
            selection: parts.selection,
            cursor: parts.cursor,
            viewport: parts.base.viewport,
            languageIdentifier: parts.base.languageIdentifier,
            formattingStyle: formattingStyle ?? parts.base.formattingStyle
        )
    }

    /// The document as it is on screen, with its text copied here on the main actor. For a command
    /// the user just gave (format, a refactoring), which answers once. Work scheduled from a pause
    /// (the bulb, hover) uses ``liveDocument(_:)`` so a large buffer is not copied on the main actor.
    private func liveDocument(caretAt overrideOffset: Int? = nil) -> Document? {
        guard let textView, let parts = liveDocumentParts(caretAt: overrideOffset) else {
            return nil
        }
        return composeLiveDocument(parts, text: textView.text, formattingStyle: textView.indentStrategy.formattingStyle)
    }

    /// The document for `parts` with its text built off the main actor from a snapshot taken now;
    /// `nil` when the buffer changed meanwhile (whatever scheduled this has a newer request coming)
    /// or the caller was cancelled.
    private func liveDocument(_ parts: LiveDocumentParts) async -> Document? {
        guard let textView, let snapshot = await textView.materializedText(priority: .userInitiated),
              snapshot.generation == parts.generation, textView.contentGeneration == parts.generation,
              textView.stringViewObjectIdentifier == parts.bufferIdentity else { return nil }
        return composeLiveDocument(parts, text: snapshot.text, formattingStyle: textView.indentStrategy.formattingStyle)
    }

    /// Apply a code action's edits to the current document.
    public func applyCodeAction(_ action: CodeAction) {
        guard let textView else {
            return
        }
        hideCodeActions()
        // A plan or command that goes with the edits must not run without them.
        guard applyOrExplain(action.edits, in: textView) else {
            return
        }
        if let plan = action.workspacePlan {
            // Always previewed: the edit lands in files the user is not looking at.
            presentWorkspaceEditPlan(plan, appliesDirectly: false)
        }
        if let command = action.command {
            onCodeActionCommand?(command)
        }
    }

    /// Refresh the outline sidebar from the symbol index; the work lives in
    /// ``OutlineController``.
    public func refreshOutline() {
        outline.refresh()
    }

    /// Asks the inlay hint provider for the hints around what is on screen; the work lives in
    /// ``InlayHintController``.
    @discardableResult
    public func acceptInlayHint(_ hint: InlayHint) -> Bool {
        inlayHints.accept(hint)
    }

    @discardableResult
    public func resolveAndAcceptInlayHint(_ hint: InlayHint) async -> Bool {
        await inlayHints.resolveAndAccept(hint)
    }

    /// The inlay hint at the caret's offset, when the selection is a caret.
    private func hintAtCaret() -> InlayHint? {
        guard let textView, textView.selectedRange.length == 0 else {
            return nil
        }
        let location = textView.selectedRange.location
        return textView.inlayHints.first { $0.utf16Offset == location && $0.kind != .inlineCompletion }
    }

    /// ⌘-click on a linked part of an inlay hint's label: go to its location, or let the provider that made
    /// the hint say what its token means. Returns whether the click was taken.
    func followInlayHintPart(_ part: InlayHintLabelPart, of hint: InlayHint) -> Bool {
        switch part.target {
        case let .location(uri, range):
            openInlayHintLocation(uri: uri, range: range)
            return true
        case .token:
            Task { [weak self] in
                guard let self else {
                    return
                }
                if case let .open(uri, range) = await self.inlayHints.activate(part, of: hint) {
                    self.openInlayHintLocation(uri: uri, range: range)
                }
            }
            return true
        }
    }

    private func openInlayHintLocation(uri: String, range: LSPRange) {
        guard let textView else {
            return
        }
        let url = URL(string: uri)
        let location = Location(
            documentID: DocumentID(), url: url, range: textRange(from: range),
            displayName: url?.lastPathComponent ?? uri
        )
        // The same path a go-to-definition result takes: this document is selected, another is the host's to open.
        if url == nil || url == textView.documentURL {
            focus(location)
        } else if onOpenLocationInOtherDocument?(location) != true {
            focus(location)
        }
    }

    public func inlayTooltip(for hint: InlayHint) async -> String? {
        await inlayHints.tooltip(for: hint)
    }

    public func refreshInlayHints(delay: TimeInterval = 0.08, reusingSharedResults: Bool = false) {
        // A host usually asks again because something besides the text changed, so a shared answer will not
        // do. One that only shows a document in a view says so, and gets what another view of it was told.
        if !reusingSharedResults { inlayHints.invalidateSharedResults() }
        inlayHints.refresh(delay: delay)
    }

    /// Asks again once scrolling pauses past the last requested range; see ``InlayHintController``.
    func refreshInlayHintsIfViewportLeftRange() {
        inlayHints.refreshIfViewportLeftRange()
    }

    // MARK: - Code vision

    /// Shows the lenses above declarations in two steps: first the room for every declaration (so the
    /// text does not move when numbers arrive), then the labels for the declarations on screen (a
    /// viewport above and below included). The work lives in ``CodeVisionRefreshController``.
    public func refreshCodeVision(delay: TimeInterval = 0.4, reusingSharedResults: Bool = false) {
        if !reusingSharedResults { codeVision.invalidateSharedResults() }
        codeVision.refresh(delay: delay)
    }

    /// Labels are computed for the viewport plus a screen above and below. Scrolling past that asks
    /// again, once scrolling pauses; see ``CodeVisionRefreshController``.
    func refreshCodeVisionIfViewportLeftRange() {
        codeVision.refreshIfViewportLeftRange()
    }

    /// Refresh breadcrumb segments for the current cursor; the work lives in
    /// ``BreadcrumbController``.
    public func refreshBreadcrumbs() {
        breadcrumbs.refresh()
    }

    private func publishBreadcrumbs(_ segments: [BreadcrumbSegment]) {
        breadcrumbBarView.update(model: BreadcrumbBarModel(segments: segments))
        onBreadcrumbsUpdated?(segments)
    }

    /// Search all open workspace documents and present results.
    public func searchWorkspace(query: String, matchWholeWord: Bool = false, useRegularExpression: Bool = false) {
        guard let workspace else {
            return
        }
        let searchQuery = WorkspaceSearchQuery(
            text: query,
            matchWholeWord: matchWholeWord,
            useRegularExpression: useRegularExpression
        )
        Task {
            let results = await workspaceSearchEngine.search(searchQuery, in: workspace)
            await MainActor.run {
                self.presentWorkspaceSearch(query: query, results: results)
            }
        }
    }

    /// `unsavedBuffers` (standardized path → text) are the open buffers with unsaved edits; those
    /// files are searched as the editor has them, not as the disk does.
    ///
    /// Disk-wide project search — the counterpart to ``searchWorkspace(query:matchWholeWord:useRegularExpression:)``,
    /// which only sees open documents. Runs off the main actor; call from an
    /// ``onRequestProjectSearch`` handler that presents its own results UI.
    public func searchProject(
        _ query: String,
        in root: URL,
        isCaseSensitive: Bool = false,
        matchWholeWord: Bool = false,
        useRegularExpression: Bool = false,
        filter: ProjectSearchFilter = .none,
        visibleRelativePaths: Set<String>? = nil,
        unsavedBuffers: [String: String] = [:]
    ) async -> [ProjectSearchResult] {
        let searchQuery = WorkspaceSearchQuery(
            text: query,
            isCaseSensitive: isCaseSensitive,
            matchWholeWord: matchWholeWord,
            useRegularExpression: useRegularExpression
        )
        return await projectSearchEngine.search(
            searchQuery, in: root, filter: filter, visibleRelativePaths: visibleRelativePaths,
            overlays: unsavedBuffers)
    }

    /// Mount the breadcrumb bar above the text view inside a container.
    public func installBreadcrumbBar(in container: NSView) {
        breadcrumbBarView.translatesAutoresizingMaskIntoConstraints = false
        if breadcrumbBarView.superview !== container {
            container.addSubview(breadcrumbBarView)
        }
        guard let textView else {
            return
        }
        NSLayoutConstraint.activate([
            breadcrumbBarView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            breadcrumbBarView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            breadcrumbBarView.topAnchor.constraint(equalTo: container.topAnchor),
            breadcrumbBarView.heightAnchor.constraint(equalToConstant: 24)
        ])
        if textView.superview === container {
            if !textView.translatesAutoresizingMaskIntoConstraints {
                // Autolayout host: pin the text view below the bar instead of nudging its frame.
                textView.topAnchor.constraint(equalTo: breadcrumbBarView.bottomAnchor).isActive = true
            } else {
                textView.frame.origin.y = 24
            }
        }
    }

    /// Mount the outline sidebar to the leading edge of a container.
    public func installOutlineSidebar(in container: NSView, width: CGFloat = 220) {
        outlineSidebarView.translatesAutoresizingMaskIntoConstraints = false
        if outlineSidebarView.superview !== container {
            container.addSubview(outlineSidebarView)
        }
        NSLayoutConstraint.activate([
            outlineSidebarView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            outlineSidebarView.topAnchor.constraint(equalTo: container.topAnchor),
            outlineSidebarView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            outlineSidebarView.widthAnchor.constraint(equalToConstant: width)
        ])
        refreshOutline()
    }

    // MARK: - Setup

    private func configureAccessoryViews() {
        breadcrumbBarView.onSelectSegment = { [weak self] segment in
            self?.focus(range: segment.range)
        }
        outlineSidebarView.onSelectItem = { [weak self] item in
            self?.focus(range: item.range)
        }
        codeActionView.onSelectAction = { [weak self] action in
            self?.applyCodeAction(action)
        }
        codeActionView.onSelectOption = { [weak self] option in
            self?.hideCodeActions()
            self?.onCodeActionCommand?(option.command)
        }
        intentionBulb.onClick = { [weak self] in
            self?.requestCodeActions()
        }
        navigationChoicesView.onChoose = { [weak self] index in
            self?.chooseNavigationChoice(index)
        }
        workspaceSearchPanelView.onSelectResult = { [weak self] result in
            self?.focusWorkspaceResult(result)
        }
    }

    /// The overlay is a *fixed* child of the text view, covering its viewport above the rendered
    /// text. `TextView.addSubview(_:)` would route it into the scrolling document container,
    /// underneath the Metal-rendered text and pinned to the top of the document, which is why
    /// popups used to be invisible anywhere but the first screen of a file.
    private func installOverlayViews(on textView: TextView) {
        overlayContainer.translatesAutoresizingMaskIntoConstraints = true
        overlayContainer.autoresizingMask = [.width, .height]
        overlayContainer.frame = textView.bounds
        overlayContainer.isHidden = true
        textView.addFixedOverlaySubview(overlayContainer)

        let overlayViews = [completionPanelView, hoverWindowView, completionDocumentationView, inlineChipView,
                            inlineLinesView, inlineFirstLineView, parameterHintsView, codeActionView, navigationChoicesView,
                            workspaceSearchPanelView, editPredictionPreviewView, inlineAssistController.bar]
        for view in overlayViews {
            view.translatesAutoresizingMaskIntoConstraints = true
            view.isHidden = true
            overlayContainer.addSubview(view)
        }
        intentionBulb.isHidden = true
        textView.addFixedOverlaySubview(intentionBulb)
        // The text view stores this closure, so it must not capture the text view (F12).
        textView.addScrollObserver { [weak self, weak textView] in
            guard let self, let textView else {
                return
            }
            self.repositionIntentionBulb()
            self.refreshInlayHintsIfViewportLeftRange()
            self.refreshCodeVisionIfViewportLeftRange()
            if textView.isUserInitiatedScroll {
                self.hideNavigationChoices()
            }
            if textView.isUserInitiatedScroll, self.isCompletionVisible || self.completionAnchor != nil {
                self.dismissCompletion()
            } else {
                self.repositionAnchoredPanels()
            }
        }
    }

    /// Keeps caret-anchored panels attached to the text while it scrolls (typing near the
    /// bottom edge scrolls the view), and drops the hover, which is tied to the mouse.
    private func repositionAnchoredPanels() {
        guard let textView, !overlayContainer.isHidden else {
            return
        }
        if !hoverWindowView.isHidden {
            hideHover()
        }
        if isCompletionVisible, let range = currentReplacementRange {
            positionPanel(completionPanelView, near: range.start.utf16Offset, in: textView, size: completionPanelView.frame.size)
        }
        let caret = textView.selectedRange.location
        if !inlineChipView.isHidden {
            inlineChipView.isHidden = true
            updateOverlayVisibility()
        }
        updateInlineLinesView()
        updateEditPredictionPreview()
        if !inlineAssistController.bar.isHidden {
            positionInlineAssistBar(in: textView)
        }
        if !parameterHintsView.isHidden {
            positionPanel(parameterHintsView, near: caret, in: textView, size: parameterHintsView.frame.size, preferAbove: true)
        }
    }

    // MARK: - Edit prediction and inline assist

    /// Places the preview of a predicted edit under the lines it changes, or hides it.
    private func updateEditPredictionPreview() {
        guard let textView, let preview = editPredictionController.previewLines() else {
            if !editPredictionPreviewView.isHidden {
                editPredictionPreviewView.isHidden = true
                updateOverlayVisibility()
            }
            return
        }
        let atEdit = editPredictionController.isCaretAtPrimaryEdit() || editPredictionController.current?.jumped == true
        let arrow = editPredictionController.primaryEditIsBelowCaret() ? "↓" : "↑"
        var hint = atEdit ? "⇥ Accept · Esc Dismiss" : "⇥ Jump to edit \(arrow) · Esc"
        if preview.otherEdits > 0 {
            hint += " · \(preview.otherEdits) more edit\(preview.otherEdits == 1 ? "" : "s") in this region"
        }
        let size = editPredictionPreviewView.configure(
            lines: preview.lines, font: textView.theme.font, textColor: .systemGreen, hintText: hint
        )
        positionPanel(editPredictionPreviewView, near: preview.anchor, in: textView, size: size)
        editPredictionPreviewView.isHidden = false
        overlayContainer.isHidden = false
    }

    private func presentInlineAssistBar(_ bar: InlineAssistBarView?, near location: Int) {
        guard let bar, let textView else {
            if !inlineAssistController.bar.isHidden {
                inlineAssistController.bar.isHidden = true
                updateOverlayVisibility()
            }
            return
        }
        inlineAssistAnchor = location
        bar.isHidden = false
        positionInlineAssistBar(in: textView)
        overlayContainer.isHidden = false
    }

    private func positionInlineAssistBar(in textView: TextView) {
        positionPanel(
            inlineAssistController.bar, near: min(inlineAssistAnchor, textView.documentLength), in: textView,
            size: InlineAssistBarView.preferredSize, preferAbove: true
        )
    }

    private func startObservingEvents() {
        // The stream, not `self`, is what the loop waits on: a strong `self` held across the loop
        // kept the controller (and through it the editor) alive until the adapter's stream ended,
        // which it never does (F12). The stream is still taken when the task starts, as before, so
        // the events the adapter publishes while the controller is being built stay unseen.
        eventTask = Task { [weak self] in
            guard let events = self?.adapter.events else {
                return
            }
            for await event in events {
                guard let self else {
                    return
                }
                await MainActor.run {
                    self.handleEditorEvent(event)
                }
            }
        }
    }

    private func handleEditorEvent(_ event: EditorEvent) {
        CompletionLatencyTrace.record(0, "editorEvent")
        guard adapterMatchesActiveTextView() else {
            return
        }
        if completionDocumentID != nil, completionOwnerChanged() {
            CompletionLatencyTrace.record(completionGeneration, "documentSwitched")
            dismissCompletion()
        }
        if case .documentChanged = event {
            editPredictionController.cancel()
            inlineAssistController.finish(keep: true)
        }
        switch event {
        case .documentChanged, .documentEdited:
            refreshDiagnostics()
            refreshOutline()
            inlayHints.refresh()
            codeVision.refresh()
            scheduleIntentionBulb()
        case .cursorMoved, .selectionChanged:
            inlineController.noteCaretMoved()
            editPredictionController.noteCaretMoved()
            dismissCompletionIfCaretLeftIdentifier()
            scheduleHoverRequest()
            refreshBreadcrumbs()
            scheduleIntentionBulb()
        case .documentOpened:
            refreshDiagnostics()
            refreshOutline()
            refreshBreadcrumbs()
            inlayHints.refresh()
            codeVision.refresh()
        default:
            break
        }
    }

    // MARK: - Completion

    /// A document built from the live text view rather than the adapter's snapshot, which lags
    /// edits by up to 200 ms: completion must see the character that was just typed.
    ///
    /// Piece-tree buffers are not copied into `TextSnapshot.text`. That copy materializes the
    /// whole document on the main thread, including untitled buffers past the piece-tree
    /// threshold (`isFileBacked` is false for those). A fresh reader is taken instead, so the
    /// provider can read the live source — including the character just typed — without waiting
    /// on that copy. Contiguous small buffers still pass their string through.
    private func makeLiveDocument() -> Document? {
        EditorPerformanceTrace.shared.measure(.completionPrepare) {
            buildLiveDocument()
        }
    }

    private func buildLiveDocument() -> Document? {
        guard let textView, let base = adapter.currentDocument else {
            return adapter.currentDocument
        }
        let caret = textView.selectedRange
        let position = livePosition(at: caret.location, in: textView)
        let endPosition = livePosition(at: caret.upperBound, in: textView)
        liveDocumentVersion += 1
        let version = base.version &+ liveDocumentVersion
        let generation = textView.contentGeneration
        let snapshot: TextSnapshot
        if let cached = cachedLiveRangeReader, cached.generation == generation {
            snapshot = TextSnapshot(
                version: version, utf16Length: cached.reader.utf16Length, text: nil, rangeReader: cached.reader
            )
        } else if let piece = textView.pieceTreeContentSnapshot() {
            let reader = TextRangeReader(utf16Length: piece.utf16Length) { offset, length in
                piece.substring(utf16Offset: offset, length: length)
            }
            cachedLiveRangeReader = (generation, reader)
            snapshot = TextSnapshot(version: version, utf16Length: piece.utf16Length, text: nil, rangeReader: reader)
        } else {
            cachedLiveRangeReader = nil
            snapshot = TextSnapshot(version: version, text: textView.text)
        }
        return Document(
            id: base.id,
            url: textView.documentURL ?? base.url,
            displayName: base.displayName,
            contentSnapshot: snapshot,
            selection: Selection(range: EditorIntelligence.TextRange(start: position, end: endPosition)),
            cursor: Cursor(position: position),
            viewport: base.viewport,
            languageIdentifier: base.languageIdentifier ?? textView.languageIdentifier,
            formattingStyle: textView.indentStrategy.formattingStyle
        )
    }

    private func livePosition(at offset: Int, in textView: TextView) -> TextPosition {
        let location = textView.lspTextLocation(at: offset)
        return TextPosition(line: location?.lineNumber ?? 0, column: location?.column ?? offset, utf16Offset: offset)
    }

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    private func requestCompletion(
        trigger: RequestTrigger, filter: CompletionContext.Filter = .all,
        commandMode: CompletionContext.CommandMode? = nil,
        // swiftlint:disable:next large_tuple
        expansion: (key: PostfixExpansionKey, word: String, caret: Int)? = nil
    ) {
        let traceBegin = CompletionLatencyTrace.isEnabled ? CompletionLatencyTrace.now() : 0
        guard let document = makeLiveDocument() else {
            completionLog.debug("request skipped: adapter has no current document")
            return
        }
        if !isCompletionVisible {
            completionPainted = false
            completionShownAt = nil
            frozenCompletionKeys = []
            frozenPrefix = nil
        }
        completionDocumentID = document.id
        completionGeneration += 1
        let generation = completionGeneration
        if CompletionLatencyTrace.isEnabled {
            if generation > 1, traceLastPresented != generation - 1 {
                CompletionLatencyTrace.record(generation - 1, "superseded", "by=\(generation)")
            }
            if let typedAt = traceTypedAt, traceBegin >= typedAt, traceBegin - typedAt < 1_000_000_000 {
                CompletionLatencyTrace.record(generation, "typed", at: typedAt)
            }
            traceTypedAt = nil
            // An open popup was already re-filtered for this keystroke, before the request: that is what the user saw.
            if let refilteredAt = traceRefilteredAt, traceBegin >= refilteredAt, traceBegin - refilteredAt < 1_000_000_000 {
                CompletionLatencyTrace.record(generation, "localRefilter", at: refilteredAt)
                CompletionLatencyTrace.expectDraw(for: generation)
            }
            traceRefilteredAt = nil
            CompletionLatencyTrace.record(generation, "requestBegin", at: traceBegin)
        }
        if let expansion {
            postfixExpansionRequest = PostfixExpansionRequest(
                generation: generation, key: expansion.key, word: expansion.word, caret: expansion.caret
            )
        } else {
            postfixExpansionRequest = nil
        }
        pendingCompletionUpdate = nil
        completionHoldTask?.cancel()
        completionHoldTask = nil
        completionIsComputing = true
        let context: CompletionContext
        if commandMode == .readOnly {
            // The buffer never changes in a read-only file, so the typed filter cannot be
            // read from it: the context carries an empty prefix at the caret.
            let caret = document.cursor.position
            context = CompletionContext(
                document: document, cursor: document.cursor, trigger: trigger, prefix: "",
                range: EditorIntelligence.TextRange(start: caret, end: caret),
                invocationCount: completionInvocationCount, mode: completionMode,
                filter: filter, commandMode: commandMode, traceID: generation
            )
        } else {
            context = makeCompletionContext(
                document: document, trigger: trigger, invocationCount: completionInvocationCount, mode: completionMode,
                filter: filter, commandMode: commandMode, traceID: generation
            )
        }
        CompletionLatencyTrace.record(
            generation, "scheduled",
            "\(trigger == .manual ? "explicit" : "automatic") \(isCompletionVisible ? "update" : "first-popup") prefix=\(context.prefix.utf16.count)"
        )
        let triggerDescription = String(describing: trigger)
        let languageID = document.languageIdentifier ?? "nil"
        let requestSummary = "request \(triggerDescription) language=\(languageID) prefix='\(context.prefix)'"
        completionLog.debug("\(requestSummary, privacy: .public) memberAccess=\(context.isMemberAccess)")
        completionTask?.cancel()
        emptyCompletionHintTask?.cancel()
        let started = Date()
        completionTask = Task { [weak self] in
            guard !Task.isCancelled, let self else {
                return
            }
            CompletionLatencyTrace.record(generation, "taskStart")
            do {
                for try await update in await self.completionEngine.completeUpdates(context: context) {
                    let elapsed = Date().timeIntervalSince(started)
                    await MainActor.run {
                        self.ingestCompletion(update, context: context, generation: generation, elapsed: elapsed)
                    }
                }
            } catch {
                // Cancelled by a newer request; that request owns the popup now.
            }
        }
    }

    /// Whether the document the adapter now reports is not the one the popup or request was made for.
    /// Cheap enough for every editor event: it reads a cached document, and only while a session is open.
    private func completionOwnerChanged() -> Bool {
        guard let owner = completionDocumentID, let current = adapter.currentDocument?.id else {
            return false
        }
        return owner != current
    }

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    private func ingestCompletion(_ update: CompletionUpdate, context: CompletionContext, generation: Int, elapsed: TimeInterval) {
        guard generation == completionGeneration else {
            CompletionLatencyTrace.record(generation, "ingest", "stale items=\(update.items.count)")
            return
        }
        if completionOwnerChanged() {
            // A tab switch that nothing else reported (the new caret is inside an identifier that starts at the same
            // offset, so the caret rules keep the popup): what arrives belongs to the file that was left.
            CompletionLatencyTrace.record(generation, "ingest", "stale-document items=\(update.items.count)")
            dismissCompletion()
            return
        }
        if let pending = postfixExpansionRequest, pending.generation == generation {
            guard let textView, textView.selectedRange == NSRange(location: pending.caret, length: 0) else {
                postfixExpansionRequest = nil
                return
            }
            // The expansion key already happened. Wait for the finished list, then apply the one
            // exact template, show a chooser, or insert the key itself. No empty-popup hint.
            guard update.isFinished else {
                return
            }
            postfixExpansionRequest = nil
            let exact = update.items.filter { $0.label == pending.word && $0.kind == .snippet }
            if exact.count == 1 {
                hideCompletionPanel()
                applyCompletion(exact[0], replacingIdentifier: true)
                return
            }
            if exact.isEmpty {
                textView.insertText(pending.key.insertedText)
                return
            }
            presentCompletion(CompletionUpdate(items: exact, isFinished: true), context: context)
            return
        }
        if commandSession?.mode != .readOnly {
            guard let textView, let live = liveIdentifierRange(), live.location == context.range.start.utf16Offset,
                  textView.selectedRange.length == 0 else {
                return
            }
        }
        if let advertisement = update.advertisement { completionAdvertisement = advertisement }
        if let emptyText = update.emptyText { completionEmptyText = emptyText }
        completionIsComputing = !update.isFinished
        let ready = update.isFinished || completionPainted || isCompletionVisible || elapsed >= 0.3
        CompletionLatencyTrace.record(
            generation, "ingest",
            "items=\(update.items.count) finished=\(update.isFinished) \(ready ? "present" : (update.items.isEmpty ? "ignore-empty" : "hold"))"
        )
        if !ready {
            if update.items.isEmpty {
                return
            }
            pendingCompletionUpdate = update
            if completionHoldTask == nil {
                completionHoldTask = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    guard !Task.isCancelled else {
                        return
                    }
                    await MainActor.run {
                        guard let self, generation == self.completionGeneration, !self.completionPainted,
                              let pending = self.pendingCompletionUpdate else { return }
                        CompletionLatencyTrace.record(generation, "holdRelease")
                        self.presentCompletion(pending, context: context)
                    }
                }
            }
            return
        }
        completionHoldTask?.cancel()
        completionHoldTask = nil
        presentCompletion(update, context: context)
    }

    private func presentCompletion(_ update: CompletionUpdate, context: CompletionContext) {
        let isManual = context.trigger == .manual
        var items = update.items
        // Sync mode: the current inline suggestion is also the popup's first item.
        if inlineController.settings.syncWithPopup, let current = inlineController.current,
           !current.suggestion.text.isEmpty {
            let synced = CompletionItem(
                label: current.suggestion.lines.first ?? current.suggestion.text,
                insertText: current.suggestion.text, kind: .text, range: context.range,
                source: "Full Line", allowsAutoInsert: false, origin: "Full Line"
            )
            syncedInlineItemID = synced.id
            items.insert(synced, at: 0)
        }
        if items.isEmpty {
            guard update.isFinished else {
                return
            }
            completionPainted = true
            completionIsComputing = false
            hideCompletionPanel()
            if isManual {
                showEmptyCompletionHint(at: context.range.end, text: update.emptyText ?? completionEmptyText ?? "No suggestions")
            }
            return
        }
        if isManual, items.count == 1, items[0].allowsAutoInsert, !isCompletionVisible,
           !context.prefix.isEmpty || context.isMemberAccess {
            applyCompletion(items[0], replacingIdentifier: false)
            return
        }
        if !isManual, !isCompletionVisible, items.allSatisfy({ $0.kind == .text }) {
            return
        }
        completionPainted = true
        if completionShownAt == nil { completionShownAt = Date() }
        completionWindowFrame = textView?.window?.frame
        unfilteredCompletionItems = items
        completionAnchor = context.range.start.utf16Offset
        refilterCompletion()
        if CompletionLatencyTrace.isEnabled, isCompletionVisible {
            CompletionLatencyTrace.record(context.traceID, "presented", "items=\(completionItems.count)")
            traceLastPresented = context.traceID
            CompletionLatencyTrace.expectDraw(for: context.traceID)
        }
    }

    /// Re-filters and re-ranks the session's items for the prefix now in the buffer, keeping the
    /// selected item selected when it survives.
    private func refilterCompletion() {
        guard let textView, let anchor = completionAnchor else {
            hideCompletionPanel()
            return
        }
        let caret = textView.selectedRange.location
        guard caret >= anchor else {
            dismissCompletion()
            return
        }
        let prefix = textView.text(in: NSRange(location: anchor, length: caret - anchor)) ?? ""
        let ranked = rankedCompletionItems(for: prefix)
        guard !ranked.isEmpty else {
            hideCompletionPanel(keepingSession: true)
            return
        }
        let previouslySelected = isCompletionVisible && completionItems.indices.contains(selectedCompletionIndex)
            ? completionItems[selectedCompletionIndex].identityKey : nil
        completionItems = ranked
        if let previouslySelected, isCompletionSelectionExplicit,
           let index = ranked.firstIndex(where: { $0.identityKey == previouslySelected }) {
            selectedCompletionIndex = index
        } else if let index = ranked.firstIndex(where: \.preselect), prefix.isEmpty {
            selectedCompletionIndex = index
        } else {
            selectedCompletionIndex = 0
        }
        let start = livePosition(at: anchor, in: textView)
        let end = livePosition(at: caret, in: textView)
        currentReplacementRange = EditorIntelligence.TextRange(start: start, end: end)
        isCompletionVisible = true
        updateCompletionPanel(prefix: prefix, reposition: true)
        if CompletionLatencyTrace.isEnabled { traceRefilteredAt = CompletionLatencyTrace.now() }
    }

    /// Ranks the session's items for the prefix, keeping the frozen order while the user is
    /// choosing and the synced inline suggestion first whatever the prefix does to its label.
    private func rankedCompletionItems(for prefix: String) -> [CompletionItem] {
        if let frozenPrefix, prefix != frozenPrefix {
            frozenCompletionKeys = []
            self.frozenPrefix = nil
        }
        var ranked: [CompletionItem]
        if let ranker = completionEngine.ranker as? DefaultRanker {
            ranked = ranker.rankSynchronously(items: unfilteredCompletionItems, prefix: prefix).map(\.item)
        } else {
            ranked = unfilteredCompletionItems.filter { CompletionMatcher.matches(prefix, $0.matchText) }
        }
        // The synced inline suggestion stays first, whatever the prefix does to its label.
        if let syncedInlineItemID, let synced = unfilteredCompletionItems.first(where: { $0.id == syncedInlineItemID }) {
            ranked.removeAll { $0.id == syncedInlineItemID }
            ranked.insert(synced, at: 0)
        }
        if !frozenCompletionKeys.isEmpty {
            ranked = freezeCompletion(ranked)
        } else if !ranked.isEmpty {
            frozenCompletionKeys = ranked.map(\.identityKey)
            frozenPrefix = prefix
        }
        return ranked
    }

    private func updateCompletionPanel(prefix: String? = nil, reposition: Bool = false) {
        guard let textView, let replacementRange = currentReplacementRange else {
            return
        }
        let typedPrefix = prefix ?? completionPrefix()
        let model = CompletionPanelModel(
            items: completionItems,
            selectedIndex: selectedCompletionIndex,
            replacementRange: replacementRange,
            prefix: typedPrefix,
            isComputing: completionIsComputing,
            advertisement: completionAdvertisement,
            // The read-only command list inserts nothing, so Tab and Enter do not differ there.
            showsKeyHint: readOnlyFilter == nil
        )
        completionPanelView.update(model: model)
        if reposition || completionPanelView.isHidden {
            positionPanel(completionPanelView, near: replacementRange.start.utf16Offset, in: textView,
                          size: CompletionPanelView.preferredSize(for: model))
        }
        completionPanelView.isHidden = false
        overlayContainer.isHidden = false
        updateGhostText(prefix: typedPrefix)
        scheduleCompletionDocumentation()
    }

    private func completionPrefix() -> String {
        guard let textView, let anchor = completionAnchor else {
            return ""
        }
        let caret = textView.selectedRange.location
        guard caret >= anchor else {
            return ""
        }
        return textView.text(in: NSRange(location: anchor, length: caret - anchor)) ?? ""
    }

    private func freezeCompletion(_ ranked: [CompletionItem]) -> [CompletionItem] {
        let byKey = Dictionary(ranked.map { ($0.identityKey, $0) }) { first, _ in first }
        var used = Set<String>()
        var frozen: [CompletionItem] = []
        for key in frozenCompletionKeys {
            if let item = byKey[key] {
                frozen.append(item)
                used.insert(key)
            }
        }
        frozen.append(contentsOf: ranked.filter { !used.contains($0.identityKey) })
        return frozen
    }

    /// Text for the hint shown when a navigation request finds nothing.
    static func noResultText(for kind: NavigationKind, languageIdentifier: String?) -> String {
        switch kind {
        case .definition:
            return "No definition found"
        case .implementation:
            return "No implementations found"
        case .superMethod:
            return "No super method found"
        case .typeDefinition:
            return "No type declaration found"
        case .siblings:
            return "No siblings found"
        case .references:
            return "No usages found"
        }
    }

    /// Shows `text` next to the caret for a moment, in the completion panel's empty state, for a
    /// host action that found nothing to do (e.g. "No more problems").
    public func showHint(_ text: String) {
        showTransientHint(text)
    }

    /// Applies edits the user asked for, and says why when an open composition refused them.
    @discardableResult
    private func applyOrExplain(_ edits: [EditorIntelligence.TextEdit], in textView: TextView) -> Bool {
        let applied = TextEditApplicator.apply(edits, in: textView)
        if !applied {
            showTransientHint(TextEditApplicator.composingMessage)
        }
        return applied
    }

    /// Shows `text` next to the caret for a moment, in the completion panel's empty state.
    private func showTransientHint(_ text: String) {
        guard let textView, !isCompletionVisible else {
            return
        }
        let utf16 = textView.selectedRange.location
        showEmptyCompletionHint(at: TextPosition(line: 0, column: utf16, utf16Offset: utf16), text: text)
    }

    private func showEmptyCompletionHint(at position: TextPosition, text: String = "No suggestions") {
        guard let textView else {
            return
        }
        let model = CompletionPanelModel(items: [], replacementRange: EditorIntelligence.TextRange(start: position, end: position), emptyText: text)
        completionPanelView.update(model: model)
        positionPanel(completionPanelView, near: position.utf16Offset, in: textView, size: CompletionPanelView.preferredSize(for: model))
        completionPanelView.isHidden = false
        overlayContainer.isHidden = false
        emptyCompletionHintTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else {
                return
            }
            await MainActor.run {
                guard let self, !self.isCompletionVisible else {
                    return
                }
                self.completionPanelView.isHidden = true
                self.updateOverlayVisibility()
            }
        }
    }

    private func hideCompletionPanel(keepingSession: Bool = false) {
        isCompletionVisible = false
        completionItems = []
        selectedCompletionIndex = 0
        currentReplacementRange = nil
        if !keepingSession {
            unfilteredCompletionItems = []
            completionAnchor = nil
            isCompletionSelectionExplicit = false
            completionInvocationCount = 1
            completionMode = .basic
            completionShownAt = nil
            completionPainted = false
            frozenCompletionKeys = []
            frozenPrefix = nil
            completionIsComputing = false
            completionAdvertisement = nil
            completionEmptyText = nil
            completionHoldTask?.cancel()
            completionHoldTask = nil
            completionDocumentID = nil
            commandSession = nil
            readOnlyFilter = nil
        }
        completionPanelView.isHidden = true
        hideCompletionDocumentation()
        hideGhostText()
        updateOverlayVisibility()
    }

    /// The identifier run around the caret: from its start up to the caret (`location`/`length`
    /// cover only the part before the caret), or `nil` without a single caret.
    /// Inside `{{ }}` the run includes `.`, so accepting `$random.uuid` replaces the whole token.
    private func liveIdentifierRange() -> NSRange? {
        guard let textView else {
            return nil
        }
        let caret = textView.selectedRange
        guard caret.length == 0 else {
            return nil
        }
        let windowStart = max(0, caret.location - 256)
        let before = textView.text(in: NSRange(location: windowStart, length: caret.location - windowStart)) ?? ""
        let localStart = CompletionTokenScan.tokenStart(utf16Text: before, caret: (before as NSString).length)
        return NSRange(location: windowStart + localStart, length: (before as NSString).length - localStart)
    }

    /// Length of the identifier characters right after the caret (replaced by Tab).
    private func identifierSuffixLength(after offset: Int) -> Int {
        guard let textView else {
            return 0
        }
        let after = textView.text(in: NSRange(location: offset, length: min(256, max(0, textView.documentLength - offset)))) ?? ""
        return CompletionTokenScan.suffixLength(utf16Text: after, template: completionOpensTemplate(caret: offset))
    }

    /// `{{` before the token at `caret`, skipping spaces and tabs. Dots stay in the token only then.
    private func completionOpensTemplate(caret: Int) -> Bool {
        guard let textView else {
            return false
        }
        let anchor = liveIdentifierRange()?.location ?? caret
        let windowStart = max(0, anchor - 64)
        let length = anchor - windowStart
        guard length > 0 else {
            return false
        }
        let before = textView.text(in: NSRange(location: windowStart, length: length)) ?? ""
        return CompletionTokenScan.opensTemplate(utf16Text: before, tokenStart: (before as NSString).length)
    }

    private func dismissCompletionIfCaretLeftIdentifier() {
        guard isCompletionVisible || completionAnchor != nil, let textView, let anchor = completionAnchor else {
            return
        }
        let caret = textView.selectedRange
        guard caret.length == 0, caret.location >= anchor, let live = liveIdentifierRange(), live.location == anchor else {
            dismissCompletion()
            return
        }
    }

    private func applyCompletion(_ item: CompletionItem, replacingIdentifier: Bool) {
        guard let textView else {
            return
        }
        // The completion replaces what is being composed, and its imports would be refused otherwise.
        textView.endComposition()
        if let command = item.command {
            applyCommandCompletion(command, item: item)
            return
        }
        completionEngine.recordAcceptance(of: item)
        let caret = textView.selectedRange.location
        let anchor = liveIdentifierRange()?.location ?? caret
        var length = caret - anchor
        if replacingIdentifier {
            length += identifierSuffixLength(after: caret)
        }
        let nsRange = NSRange(location: anchor, length: max(0, length))
        // Text the developer already has after the caret (`foo|(x)`, `new Foo|<T>()`, `(Foo|)`) is
        // never written a second time; see `CompletionInsertion`.
        let upperBound = nsRange.upperBound
        let tailLength = max(0, textView.documentLength - upperBound)
        let nextCharacter = textView.text(in: NSRange(location: upperBound, length: min(1, tailLength)))
        let following = textView.text(in: NSRange(location: upperBound, length: min(16, tailLength))) ?? ""
        let insertion = CompletionInsertion.resolve(item, nextCharacter: nextCharacter, following: following)
        if insertion.isSnippet {
            insertSnippetCompletion(item, insertion: insertion, nsRange: nsRange, in: textView)
            return
        }

        let insertText = insertion.text
        let caretOffset = insertion.caretOffset

        // One step of its own: not split by the imports, which are a step when applied alone, and not
        // joined to the prefix typed before it.
        textView.performUndoStep {
            if textView.isMultiCursorActive {
                // Apply the same relative edit -- "replace these N characters around the primary
                // caret" -- at every caret, not just the primary one.
                let relativeStartOffset = nsRange.location - caret
                textView.replaceAtAllSelections(relativeStartOffset: relativeStartOffset, length: nsRange.length, with: insertText)
            } else {
                textView.replace(nsRange, withText: insertText)
                if let caretOffset {
                    textView.selectedRange = NSRange(location: nsRange.location + caretOffset, length: 0)
                }
            }
            applyAdditionalEdits(item.additionalEdits, in: textView)
        }

        if item.triggersSignatureHelp {
            requestSignatureHelp()
        }
    }

    /// Inserts a snippet completion: additional edits first (imports, deleted receiver), then
    /// the snippet at the range those edits moved, so one undo puts the whole template back.
    private func insertSnippetCompletion(
        _ item: CompletionItem,
        insertion: CompletionInsertion,
        nsRange: NSRange,
        in textView: TextView
    ) {
        let parser = SnippetParser()
        let nodes = parser.parse(item.insertText)
        let expander = SnippetExpander(
            nodes: nodes,
            context: SnippetExpansionContext(selectedText: textView.text(in: nsRange) ?? "")
        )
        let expansion = expander.expand()
        // Imports and the deleted receiver sit before the snippet. Apply them first, then
        // insert at the range those edits moved, so one undo puts the whole template back.
        let shifted = TextEditApplicator.shifted(nsRange, by: item.additionalEdits)
        textView.performUndoStep {
            applyAdditionalEdits(item.additionalEdits, in: textView)
            if textView.isMultiCursorActive {
                // Multi-caret completion still collapses placeholders: there is no per-caret
                // tab-stop session, so every site gets the default snippet text.
                let relativeStartOffset = shifted.location - textView.selectedRange.location
                textView.replaceAtAllSelections(
                    relativeStartOffset: relativeStartOffset,
                    length: shifted.length,
                    with: expansion.text
                )
            } else {
                textView.insertSnippet(expansion, replacing: shifted)
            }
        }
    }

    /// Accepts a command item: deletes the trigger dots and typed filter in one undo group,
    /// selects the item's target range if it has one, then runs the action or code action.
    private func applyCommandCompletion(_ command: CompletionCommand, item: CompletionItem) {
        guard let textView else {
            return
        }
        completionEngine.recordAcceptance(of: item)
        let session = commandSession
        commandSession = nil
        readOnlyFilter = nil
        if session?.mode != .readOnly {
            let caret = textView.selectedRange.location
            // `acceptSelectedCompletion` hides the panel first, which clears the session:
            // fall back to the dots (and filter text) right before the caret.
            var triggerStart = session?.triggerStart ?? caret
            if session == nil {
                triggerStart = liveIdentifierRange()?.location ?? caret
                while triggerStart > 0, textView.text(in: NSRange(location: triggerStart - 1, length: 1)) == "." {
                    triggerStart -= 1
                }
            }
            let range = NSRange(location: triggerStart, length: max(0, caret - triggerStart))
            if range.length > 0, range.upperBound <= textView.documentLength {
                textView.undoManager?.beginUndoGrouping()
                textView.replace(range, withText: "")
                textView.undoManager?.endUndoGrouping()
            }
        }
        switch command {
        case let .editorAction(id, selecting):
            if let selecting {
                let nsRange = TextEditApplicator.nsRange(for: selecting, in: textView)
                textView.selectedRange = nsRange
            }
            _ = textView.perform(EditorActionID(id))
        case .codeAction(let action):
            applyCodeAction(action)
        }
    }

    /// Re-filters the read-only command list against the virtual filter text.
    private func refilterReadOnlyCommands() {
        guard let filter = readOnlyFilter else {
            return
        }
        let ranked = unfilteredCompletionItems.filter { item in
            filter.isEmpty || CompletionMatcher.matches(filter, item.matchText)
        }
        guard !ranked.isEmpty else {
            hideCompletionPanel(keepingSession: true)
            readOnlyFilter = filter
            return
        }
        completionItems = ranked
        selectedCompletionIndex = 0
        isCompletionVisible = true
        updateCompletionPanel(prefix: filter)
    }

    private func applyAdditionalEdits(_ edits: [EditorIntelligence.TextEdit], in textView: TextView) {
        guard !edits.isEmpty else {
            return
        }
        TextEditApplicator.apply(edits, in: textView)
    }

    private func moveCompletionSelection(delta: Int, wrapping: Bool = true) {
        guard isCompletionVisible, !completionItems.isEmpty else {
            return
        }
        isCompletionSelectionExplicit = true
        let count = completionItems.count
        if wrapping {
            selectedCompletionIndex = (selectedCompletionIndex + delta % count + count) % count
        } else {
            selectedCompletionIndex = max(0, min(count - 1, selectedCompletionIndex + delta))
        }
        updateCompletionPanel()
    }

    /// A click on a completion row moves the selection there (mirrors arrow-key navigation)
    /// without accepting it, matching how a hover/click-to-highlight list normally behaves.
    private func selectCompletionRow(_ index: Int) {
        guard isCompletionVisible, completionItems.indices.contains(index) else {
            return
        }
        isCompletionSelectionExplicit = true
        selectedCompletionIndex = index
        updateCompletionPanel()
    }

    /// A double-click on a completion row accepts that item directly, regardless of which row is
    /// currently selected.
    private func acceptCompletionRow(_ index: Int) {
        guard isCompletionVisible, completionItems.indices.contains(index) else {
            return
        }
        selectedCompletionIndex = index
        acceptSelectedCompletion()
    }

    // MARK: - Hover

    private func scheduleHoverRequest() {
        // A popup left over from the previous position would sit over the wrong symbol.
        if !hoverWindowView.isHidden { hideHover() }
        hoverTask?.cancel()
        hoverTask = Task { [weak self] in
            let delay = await MainActor.run { [weak self] in self?.tooltipDelay ?? 0.5 }
            try? await Task.sleep(nanoseconds: UInt64(max(delay, 0) * 1_000_000_000))
            guard !Task.isCancelled, let self else {
                return
            }
            await MainActor.run {
                self.requestHover(trigger: .idle)
            }
        }
    }

    private func showHover(_ result: HoverResult, document: Document) {
        presentHover(
            markdown: result.contents,
            anchorRange: result.range ?? document.selection.range,
            actions: result.actions
        )
    }

    private func presentHover(
        markdown: String,
        anchorRange: EditorIntelligence.TextRange,
        actions: [HoverAction] = []
    ) {
        guard let textView else {
            return
        }
        let model = HoverWindowModel(
            contents: markdown,
            anchorRange: anchorRange,
            isMarkdown: true,
            actions: actions
        )
        hoverWindowView.update(model: model)
        positionPanel(
            hoverWindowView,
            near: anchorRange.start.utf16Offset,
            in: textView,
            size: HoverWindowView.preferredSize(for: model)
        )
        hoverWindowView.isHidden = false
        overlayContainer.isHidden = false
    }

    private func hideHover() {
        hoverWindowView.isHidden = true
        isMouseHoverVisible = false
        mouseHoverTarget = nil
        updateOverlayVisibility()
    }

    // MARK: - Mouse hover and error descriptions

    /// What the pointer is resting on: the range that identifies it, and the diagnostics there.
    private struct MouseHoverTarget {
        var range: NSRange
        var diagnostics: [TextViewDiagnostic]
    }

    private func handleMouseMoved(_ event: NSEvent) {
        guard event.type == .mouseMoved, let textView else {
            return
        }
        updateInlineHover(at: textView.convert(event.locationInWindow, from: nil), in: textView)
        updateInlayPartUnderline(for: event, in: textView)
        // On a chip with something to say, the chip's tooltip is the hover; the text under it is not.
        if updateInlayHover(atWindowLocation: event.locationInWindow, in: textView) {
            cancelMouseHover()
            return
        }
        guard showsDiagnosticTooltips || showsDocumentationOnMouseHover else {
            return
        }
        // Command-hover underlines a symbol for navigation (`JumpToDefinitionController`).
        guard !event.modifierFlags.contains(.command) else {
            cancelMouseHover()
            return
        }
        let point = textView.convert(event.locationInWindow, from: nil)
        // Moving onto the popup (to read or copy from it) must not dismiss it.
        guard !isPointOverOverlayPanel(point) else {
            return
        }
        guard let target = mouseHoverTarget(at: point, in: textView) else {
            cancelMouseHover()
            return
        }
        guard target.range != mouseHoverTarget else {
            return
        }
        cancelMouseHover()
        mouseHoverTarget = target.range
        let range = target.range
        mouseHoverTask = Task { [weak self] in
            let delay = await MainActor.run { [weak self] in self?.tooltipDelay ?? 0.5 }
            try? await Task.sleep(nanoseconds: UInt64(max(delay, 0) * 1_000_000_000))
            guard !Task.isCancelled else {
                return
            }
            await self?.showMouseHover(for: target, expectedRange: range)
        }
    }

    /// ⌘ over a linked part of a chip underlines it and shows the pointing hand, as ⌘ over a symbol does.
    private func updateInlayPartUnderline(for event: NSEvent, in textView: TextView) {
        guard event.modifierFlags.contains(.command),
              let hit = textView.inlayHintPart(atWindowLocation: event.locationInWindow) else {
            if textView.hoveredInlayPart != nil {
                textView.hoveredInlayPart = nil
                if isInlayPartCursorShown { NSCursor.arrow.set(); isInlayPartCursorShown = false }
            }
            return
        }
        textView.hoveredInlayPart = (hit.anchor, hit.part.range)
        NSCursor.pointingHand.set()
        isInlayPartCursorShown = true
    }

    /// Starts, keeps or ends the tooltip for the chip under the pointer. Returns whether the pointer is on a chip
    /// that has (or can resolve) a tooltip.
    private func updateInlayHover(atWindowLocation location: NSPoint, in textView: TextView) -> Bool {
        guard showsDocumentationOnMouseHover,
              let hint = textView.inlayHint(atWindowLocation: location),
              hint.tooltip != nil || hint.resolutionData != nil else {
            cancelInlayHover()
            return false
        }
        guard hint.utf16Offset != inlayHoverAnchor else {
            return true
        }
        cancelInlayHover()
        inlayHoverAnchor = hint.utf16Offset
        inlayHoverTask = Task { [weak self] in
            let delay = await MainActor.run { [weak self] in self?.tooltipDelay ?? 0.5 }
            try? await Task.sleep(nanoseconds: UInt64(max(delay, 0) * 1_000_000_000))
            guard !Task.isCancelled, let self else {
                return
            }
            guard let tooltip = await self.inlayHints.tooltip(for: hint), !tooltip.isEmpty, !Task.isCancelled,
                  self.inlayHoverAnchor == hint.utf16Offset else { return }
            let position = TextPosition(line: 0, column: 0, utf16Offset: hint.utf16Offset)
            self.presentHover(markdown: tooltip, anchorRange: EditorIntelligence.TextRange(start: position, end: position))
            self.isInlayHoverVisible = true
        }
        return true
    }

    private func cancelInlayHover() {
        inlayHoverTask?.cancel()
        inlayHoverTask = nil
        inlayHoverAnchor = nil
        if isInlayHoverVisible {
            isInlayHoverVisible = false
            hideHover()
        }
    }

    private func cancelMouseHover() {
        mouseHoverTask?.cancel()
        mouseHoverTask = nil
        let wasShowing = isMouseHoverVisible
        mouseHoverTarget = nil
        if wasShowing {
            hideHover()
        }
    }

    /// The diagnostic or identifier under `point` (in the text view's coordinates), or `nil`
    /// when the pointer is not on text a tooltip applies to. Reads a short window around the
    /// character, never the whole document: this runs on every mouse movement.
    private func mouseHoverTarget(at point: CGPoint, in textView: TextView) -> MouseHoverTarget? {
        guard textView.bounds.contains(point), let index = textView.characterIndex(at: point) else {
            return nil
        }
        func isOnText(_ range: NSRange) -> Bool {
            // The pointer is still on what the pending or showing tooltip is about: skip the
            // layout lookups below, this runs on every mouse movement.
            if range == mouseHoverTarget {
                return true
            }
            // `characterIndex(at:)` snaps to the nearest character, so make sure the pointer is
            // really over the range's first line of text.
            let start = textView.caretRectInViewport(at: range.location)
            let end = textView.caretRectInViewport(at: NSMaxRange(range))
            guard point.y >= start.minY, point.y <= start.maxY else {
                return false
            }
            return start.minY != end.minY || (point.x >= start.minX && point.x <= end.minX)
        }
        if showsDiagnosticTooltips {
            let diagnostics = textView.diagnostics(at: index)
            if let first = diagnostics.first, isOnText(first.range) {
                return MouseHoverTarget(range: first.range, diagnostics: diagnostics)
            }
        }
        guard showsDocumentationOnMouseHover, let identifier = identifierRange(around: index, in: textView),
              isOnText(identifier) else {
            return nil
        }
        return MouseHoverTarget(range: identifier, diagnostics: [])
    }

    private func isPointOverOverlayPanel(_ point: CGPoint) -> Bool {
        [hoverWindowView, completionPanelView, codeActionView].contains { !$0.isHidden && $0.frame.contains(point) }
    }

    private func identifierRange(around index: Int, in textView: TextView) -> NSRange? {
        let window = 128
        let start = max(0, index - window)
        let length = min(textView.documentLength, index + window) - start
        guard length > 0, let slice = textView.text(in: NSRange(location: start, length: length)) as NSString? else {
            return nil
        }
        func isIdentifier(_ unit: unichar) -> Bool {
            (unit >= 48 && unit <= 57) || (unit >= 65 && unit <= 90) || (unit >= 97 && unit <= 122) || unit == 95 || unit == 36 || unit > 127
        }
        let local = index - start
        guard local >= 0, local < slice.length, isIdentifier(slice.character(at: local)) else {
            return nil
        }
        var first = local
        while first > 0, isIdentifier(slice.character(at: first - 1)) { first -= 1 }
        var last = local + 1
        while last < slice.length, isIdentifier(slice.character(at: last)) { last += 1 }
        let digit = slice.character(at: first)
        guard !(digit >= 48 && digit <= 57) else {
            return nil
        }
        return NSRange(location: start + first, length: last - first)
    }

    private func showMouseHover(for target: MouseHoverTarget, expectedRange: NSRange) async {
        guard mouseHoverTarget == expectedRange, let textView else {
            return
        }
        let anchor = hoverPosition(at: expectedRange.location, in: textView)
        let anchorRange = EditorIntelligence.TextRange(start: anchor, end: anchor)
        if !target.diagnostics.isEmpty {
            presentHover(
                markdown: Self.diagnosticMarkdown(target.diagnostics, title: diagnosticTitleProvider), anchorRange: anchorRange
            )
            isMouseHoverVisible = true
            return
        }
        guard let document = liveDocument(caretAt: expectedRange.location) else {
            return
        }
        let context = HoverContext(
            document: document,
            cursor: document.cursor,
            selection: document.selection,
            trigger: .manual,
            isPointerHover: true
        )
        guard let result = await hoverEngine.hover(context: context),
              !Task.isCancelled, mouseHoverTarget == expectedRange else { return }
        presentHover(markdown: result.contents, anchorRange: result.range ?? anchorRange, actions: result.actions)
        isMouseHoverVisible = true
    }

    private func hoverPosition(at offset: Int, in textView: TextView) -> TextPosition {
        let location = textView.lspTextLocation(at: offset)
        return TextPosition(line: location?.lineNumber ?? 0, column: location?.column ?? offset, utf16Offset: offset)
    }

    /// Shows the message of the error or warning at the caret (IntelliJ's Show Error Description).
    public func showErrorDescription() {
        guard let textView else {
            return
        }
        let caret = textView.selectedRange.location
        var diagnostics = textView.diagnostics(at: caret)
        if diagnostics.isEmpty, caret > 0 {
            // A caret just after the last character of a squiggle still means that squiggle.
            diagnostics = textView.diagnostics(at: caret - 1)
        }
        guard !diagnostics.isEmpty else {
            showTransientHint("No errors or warnings at the caret")
            return
        }
        let anchor = hoverPosition(at: diagnostics[0].range.location, in: textView)
        presentHover(
            markdown: Self.diagnosticMarkdown(diagnostics, title: diagnosticTitleProvider),
            anchorRange: EditorIntelligence.TextRange(start: anchor, end: anchor)
        )
    }

    /// The popup text for `diagnostics`: one paragraph each, severity in bold, then the message
    /// and where it came from.
    static func diagnosticMarkdown(
        _ diagnostics: [TextViewDiagnostic],
        title: ((_ source: String, _ code: String) -> String?)? = nil
    ) -> String {
        diagnostics.map { diagnostic in
            let label: String
            switch diagnostic.severity {
            case .error:
                label = "Error"
            case .warning:
                label = "Warning"
            case .information:
                label = "Info"
            case .hint:
                label = "Hint"
            }
            let message = diagnostic.message.isEmpty ? "No description available." : diagnostic.message
            var origin = diagnostic.source ?? ""
            if let source = diagnostic.source, let code = diagnostic.code, let name = title?(source, code) {
                origin = "\(name) · \(source)"
            }
            let source = origin.isEmpty ? "" : "  \n*\(origin)*"
            return "**\(label):** \(message)\(source)"
        }.joined(separator: "\n\n")
    }

    // MARK: - Completion documentation

    /// Asks the hover engine about the document as it would read with the selected item
    /// accepted, caret on the inserted name: every language with a hover provider gets
    /// documentation for completion items this way, with no completion-specific resolver.
    /// The text before the anchor is unchanged, so the anchor's position holds in both.
    private func scheduleCompletionDocumentation() {
    // swiftlint:disable:previous function_body_length
        guard showsCompletionDocumentation, isCompletionVisible, let item = selectedCompletionItem, !item.isSnippet,
              let textView else {
            hideCompletionDocumentation()
            return
        }
        // Command items show their own preview (a code action's changed lines) instead of hover.
        if item.command != nil {
            completionDocumentationKey = item.identityKey
            if let documentation = item.documentation, !documentation.isEmpty {
                showCompletionDocumentation(documentation)
            } else {
                completionDocumentation = nil
                completionDocumentationView.isHidden = true
                updateOverlayVisibility()
            }
            return
        }
        // Checked before touching the buffer: re-filtering keeps the selection on most keystrokes.
        let key = item.identityKey
        guard key != completionDocumentationKey else {
            return
        }
        completionDocumentationKey = key
        completionDocumentationTask?.cancel()
        // Main thread: only the snapshot (a piece-tree reader for large buffers, like completion's
        // own document) and positions. The text itself is assembled off the main thread.
        guard let document = buildLiveDocument() else {
            return
        }
        let caret = textView.selectedRange.location
        let anchor = liveIdentifierRange()?.location ?? caret
        guard anchor <= caret else {
            return
        }
        let position = livePosition(at: anchor, in: textView)
        let engine = hoverEngine
        completionDocumentationTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard !Task.isCancelled else {
                return
            }
            let result = await runDetached(priority: .userInitiated) { () -> HoverResult? in
                let text = document.text as NSString
                guard caret <= text.length else {
                    return nil
                }
                let hypothetical = text.replacingCharacters(in: NSRange(location: anchor, length: caret - anchor), with: item.insertText)
                // A fresh id: the hover cache is keyed by document and caret, and this text isn't the document's.
                let preview = Document(
                    id: DocumentID(), url: document.url, displayName: document.displayName,
                    contentSnapshot: TextSnapshot(version: document.version, text: hypothetical),
                    selection: Selection(range: EditorIntelligence.TextRange(start: position, end: position)),
                    cursor: Cursor(position: position), viewport: document.viewport,
                    languageIdentifier: document.languageIdentifier
                )
                return await engine.hover(context: HoverContext(document: preview, cursor: preview.cursor,
                                                                selection: preview.selection, trigger: .manual))
            }
            guard !Task.isCancelled, let self, self.completionDocumentationKey == key, self.isCompletionVisible else {
                return
            }
            if let result, !result.contents.isEmpty {
                self.showCompletionDocumentation(result.contents)
            } else {
                self.completionDocumentation = nil
                self.completionDocumentationView.isHidden = true
                self.updateOverlayVisibility()
            }
        }
    }

    private func showCompletionDocumentation(_ markdown: String) {
        let model = HoverWindowModel(contents: markdown, anchorRange: currentReplacementRange ?? EditorIntelligence.TextRange(
            start: TextPosition(line: 0, column: 0, utf16Offset: 0), end: TextPosition(line: 0, column: 0, utf16Offset: 0)
        ), isMarkdown: true)
        completionDocumentationView.update(model: model)
        completionDocumentation = markdown
        let size = HoverWindowView.preferredSize(for: model)
        let panel = completionPanelView.frame
        let bounds = overlayContainer.bounds
        // Right of the popup when it fits, else left of it; top-aligned with it.
        var x = panel.maxX + 4
        if x + size.width > bounds.maxX - 2 { x = max(bounds.minX + 2, panel.minX - 4 - size.width) }
        let y = min(max(bounds.minY + 2, panel.minY), max(bounds.minY + 2, bounds.maxY - size.height - 2))
        completionDocumentationView.frame = CGRect(origin: CGPoint(x: x, y: y), size: size)
        completionDocumentationView.isHidden = false
        overlayContainer.isHidden = false
    }

    private func hideCompletionDocumentation() {
        completionDocumentationTask?.cancel()
        completionDocumentationTask = nil
        completionDocumentationKey = nil
        completionDocumentation = nil
        completionDocumentationView.isHidden = true
    }

    /// Positions (or hides) the multi-line ghost's extra lines in the reserved room
    /// under the caret line. Called when the suggestion changes, and on scroll through
    /// `repositionAnchoredPanels`.
    private func updateInlineLinesView() {
        guard let current = inlineController.current, let textView else {
            hideInlineLinesViews()
            return
        }
        let font = textView.theme.font
        let color = textView.theme.inlineCompletionTextColor
            ?? textView.theme.textColor(for: "comment")
            ?? NSColor.secondaryLabelColor
        // On an empty line the suggestion's first line has no text fragment to be drawn in: draw it here.
        let firstLineIsOverlay = !(current.suggestion.lines.first ?? "").isEmpty && textView.isEmptyLine(atLocation: current.anchor)
        if firstLineIsOverlay {
            inlineFirstLineView.update(lines: [current.suggestion.lines[0]], font: font, textColor: color)
            overlayContainer.frame = textView.bounds
            raiseOverlayContainer(in: textView)
            let caret = overlayContainer.convert(textView.caretRectInViewport(at: current.anchor), from: textView)
            let size = InlineCompletionLinesView.size(of: [current.suggestion.lines[0]], font: font)
            inlineFirstLineView.frame = CGRect(
                x: caret.minX, y: caret.minY + max(0, (caret.height - size.height) / 2), width: size.width, height: size.height
            )
            inlineFirstLineView.isHidden = false
            overlayContainer.isHidden = false
        } else if !inlineFirstLineView.isHidden {
            inlineFirstLineView.isHidden = true
            updateOverlayVisibility()
        }
        guard current.suggestion.lines.count > 1 else {
            if !inlineLinesView.isHidden {
                inlineLinesView.isHidden = true
                updateOverlayVisibility()
            }
            return
        }
        let extra = Array(current.suggestion.lines.dropFirst())
        inlineLinesView.update(lines: extra, font: font, textColor: color)
        // The extra lines start at the caret line's first character, just below it.
        let ns = textView.text as NSString
        var lineStart = current.anchor
        while lineStart > 0, ns.character(at: lineStart - 1) != 0x0A { lineStart -= 1 }
        overlayContainer.frame = textView.bounds
        raiseOverlayContainer(in: textView)
        let caret = overlayContainer.convert(textView.caretRectInViewport(at: current.anchor), from: textView)
        let start = overlayContainer.convert(textView.caretRectInViewport(at: lineStart), from: textView)
        let size = InlineCompletionLinesView.size(of: extra, font: font)
        inlineLinesView.frame = CGRect(x: start.minX, y: caret.maxY, width: size.width, height: size.height)
        inlineLinesView.isHidden = false
        overlayContainer.isHidden = false
    }

    private func hideInlineLinesViews() {
        var changed = false
        for view in [inlineLinesView, inlineFirstLineView] where !view.isHidden {
            view.isHidden = true
            changed = true
        }
        if changed { updateOverlayVisibility() }
    }

    /// Shows the accept-keys chip when the pointer rests on the ghost text.
    private func updateInlineHover(at point: CGPoint, in textView: TextView) {
        guard let current = inlineController.current, let firstLine = current.suggestion.lines.first else {
            inlineChipTask?.cancel()
            if !inlineChipView.isHidden { inlineChipView.isHidden = true; updateOverlayVisibility() }
            return
        }
        let caret = textView.caretRectInViewport(at: current.anchor)
        let width = (firstLine as NSString).size(withAttributes: [.font: textView.theme.font]).width
        let ghost = CGRect(x: caret.maxX, y: caret.minY, width: width, height: caret.height).insetBy(dx: -2, dy: -2)
        guard ghost.contains(point) else {
            inlineChipTask?.cancel()
            if !inlineChipView.isHidden { inlineChipView.isHidden = true; updateOverlayVisibility() }
            return
        }
        guard inlineChipView.isHidden else {
            return
        }
        inlineChipTask?.cancel()
        inlineChipTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled, let self, self.inlineController.isVisible else {
                return
            }
            self.inlineChipView.configure(acceptKey: self.inlineController.settings.acceptKey)
            self.positionPanel(
                self.inlineChipView, near: current.anchor, in: textView,
                size: self.inlineChipView.frame.size, preferAbove: true
            )
            self.inlineChipView.isHidden = false
            self.overlayContainer.isHidden = false
        }
    }

    // MARK: - Ghost Text

    /// Previews the rest of the selected item after the caret, when it extends what was
    /// typed. Uses the inline completion presentation, so the popup preview and a model
    /// suggestion look (and measure) the same.
    private func updateGhostText(prefix: String) {
        guard inlineController.current == nil else {
            return
        }
        guard let item = selectedCompletionItem, !item.isSnippet, let textView,
              item.insertText.hasPrefix(prefix), item.insertText.count > prefix.count else {
            hideGhostText()
            return
        }
        let suffix = String(item.insertText.dropFirst(prefix.count))
        textView.inlineCompletion = InlineCompletionPresentation(
            utf16Offset: textView.selectedRange.location, text: suffix
        )
    }

    private func hideGhostText() {
        guard inlineController.current == nil, let textView else {
            return
        }
        textView.inlineCompletion = nil
    }

    // MARK: - Parameter Hints

    /// Show parameter hints anchored near the cursor.
    public func showParameterHints(_ model: ParameterHintsModel) {
        guard let textView else {
            return
        }
        parameterHintsView.update(model: model)
        // Above the caret, like IntelliJ's parameter info, so it doesn't cover the completion list.
        positionPanel(
            parameterHintsView,
            near: textView.selectedRange.location,
            in: textView,
            size: NSSize(width: 420, height: ParameterHintsView.preferredHeight(for: model)),
            preferAbove: true
        )
        parameterHintsView.isHidden = false
        overlayContainer.isHidden = false
    }

    public func hideParameterHints() {
        parameterHintsView.isHidden = true
        updateOverlayVisibility()
    }

    /// Whether the parameter info popup is on screen (used by the UI tests).
    var isShowingParameterHints: Bool { !parameterHintsView.isHidden }

    /// Asks the provider for the signatures around the caret. A manual request (Parameter Info)
    /// says so when there is no call to show; the automatic one after `(` and `,` stays silent.
    private func requestSignatureHelp(isManual: Bool = false) {
        guard let signatureHelpProvider, let document = makeLiveDocument() else {
            return
        }
        signatureHelpTask?.cancel()
        signatureHelpTask = Task { [weak self] in
            guard let self else {
                return
            }
            let model = await signatureHelpProvider.signatureHelp(for: document, at: document.cursor.position)
            guard !Task.isCancelled else {
                return
            }
            await MainActor.run {
                if let model {
                    self.showParameterHints(model)
                } else {
                    self.hideParameterHints()
                    if isManual {
                        self.showTransientHint("No parameter info here")
                    }
                }
            }
        }
    }

    // MARK: - Code Actions

    private func showCodeActions(_ actions: [CodeAction], anchorRange: EditorIntelligence.TextRange) {
        guard let textView else {
            return
        }
        codeActionView.update(model: CodeActionModel(actions: actions, anchorRange: anchorRange))
        positionPanel(
            codeActionView,
            near: anchorRange.start.utf16Offset,
            in: textView,
            size: codeActionView.preferredSize
        )
        codeActionView.isHidden = false
        overlayContainer.isHidden = false
        codeActionView.selectRow(0)
    }

    private func hideCodeActions() {
        codeActionView.isHidden = true
        updateOverlayVisibility()
    }

    /// The bulb follows the caret after it settles. A move cancels the previous check, so typing
    /// never waits on it.
    private func scheduleIntentionBulb() {
        if textView?.selectedRange.location != intentionBulbOffset {
            intentionBulb.isHidden = true
        }
        intentionBulbTask?.cancel()
        intentionBulbTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled, let self else {
                return
            }
            await self.refreshIntentionBulb()
        }
    }

    private func refreshIntentionBulb() async {
        guard let codeActionProvider, let textView, let parts = liveDocumentParts() else {
            intentionBulb.isHidden = true
            return
        }
        // The text is built off the main actor; a buffer edited meanwhile has a newer bulb check coming.
        guard let document = await liveDocument(parts) else {
            return
        }
        let offset = document.cursor.position.utf16Offset
        let kind = await codeActionProvider.bulb(for: document, at: document.cursor.position, diagnostics: latestDiagnostics)
        guard !Task.isCancelled, textView.selectedRange.location == offset else {
            return
        }
        intentionBulbKind = kind
        intentionBulbOffset = offset
        repositionIntentionBulb()
    }

    /// Draws the bulb in the gutter beside the caret line. It is not a gutter column, so breakpoints
    /// and run buttons keep their places.
    private func repositionIntentionBulb() {
        guard let textView, intentionBulbKind != .none else {
            intentionBulb.isHidden = true
            return
        }
        let caret = textView.caretRectInViewport(at: intentionBulbOffset)
        let size: CGFloat = 16
        guard caret.height > 1, textView.bounds.intersects(caret.insetBy(dx: 0, dy: -4)) else {
            intentionBulb.isHidden = true
            return
        }
        let x = max(2, caret.minX - size - 2)
        let y = caret.minY + max(0, (caret.height - size) / 2)
        intentionBulb.frame = CGRect(x: x, y: y, width: size, height: size)
        let isFix = intentionBulbKind == .quickFix
        intentionBulb.contentTintColor = isFix ? .systemRed : .systemYellow
        intentionBulb.toolTip = isFix ? "Show quick fixes" : "Show intention actions"
        intentionBulb.setAccessibilityLabel(isFix ? "Quick fixes" : "Intention actions")
        intentionBulb.isHidden = false
    }

    // MARK: - Navigation Choices

    private func showNavigationChoices(_ locations: [Location], anchor: NSRange, name: String) {
        guard let textView else {
            return
        }
        navigationChoices = locations
        let model = NavigationChoicesModel(identifier: name, locations: locations)
        navigationChoicesView.update(model: model)
        positionPanel(
            navigationChoicesView,
            near: anchor.location,
            in: textView,
            size: NavigationChoicesView.preferredSize(for: model)
        )
        navigationChoicesView.isHidden = false
        overlayContainer.isHidden = false
        navigationChoicesView.selectRow(0)
    }

    private func chooseNavigationChoice(_ index: Int) {
        guard navigationChoices.indices.contains(index) else {
            return
        }
        let location = navigationChoices[index]
        hideNavigationChoices()
        focus(location)
    }

    private func hideNavigationChoices() {
        guard !navigationChoicesView.isHidden else {
            return
        }
        navigationChoicesView.isHidden = true
        navigationChoices = []
        updateOverlayVisibility()
    }

    // MARK: - Workspace Search

    private func presentWorkspaceSearch(query: String, results: [WorkspaceSearchResult]) {
        guard let textView, let document = adapter.currentDocument else {
            return
        }
        workspaceSearchPanelView.update(model: WorkspaceSearchModel(query: query, results: results))
        positionPanel(
            workspaceSearchPanelView,
            near: document.cursor.position.utf16Offset,
            in: textView,
            size: NSSize(width: 480, height: 180)
        )
        workspaceSearchPanelView.isHidden = false
        overlayContainer.isHidden = false
    }

    public func hideWorkspaceSearch() {
        workspaceSearchPanelView.isHidden = true
        updateOverlayVisibility()
    }

    // MARK: - Navigation Helpers

    private func focus(range: EditorIntelligence.TextRange) {
        guard let textView else {
            return
        }
        let nsRange = TextEditApplicator.nsRange(for: range, in: textView)
        textView.selectedRanges = [nsRange]
        textView.scrollRangeToVisible(nsRange)
    }

    private func focusWorkspaceResult(_ result: WorkspaceSearchResult) {
        focus(range: result.range)
        hideWorkspaceSearch()
    }

    // MARK: - Keyboard

    /// The caret line ends in `.key` and `key` is an enabled postfix template. Bounded to the
    /// caret line, at most 400 UTF-16 units, so it can run on the key itself.
    private func postfixTemplateWord(beforeCaretIn textView: TextView, keys: Set<String>) -> String? {
        let caret = textView.selectedRange
        guard caret.length == 0, caret.location > 0 else {
            return nil
        }
        let length = min(caret.location, 400)
        guard let chunk = textView.text(in: NSRange(location: caret.location - length, length: length)) else {
            return nil
        }
        let ns = chunk as NSString
        var lineStart = 0
        if ns.length > 0 {
            var index = ns.length - 1
            while index >= 0 {
                let unit = ns.character(at: index)
                if unit == 10 || unit == 13 {
                    lineStart = index + 1
                    break
                }
                if index == 0 { break }
                index -= 1
            }
        }
        let line = ns.substring(from: lineStart)
        let lineRange = NSRange(location: 0, length: (line as NSString).length)
        guard let expression = Self.postfixKeyExpression,
              let match = expression.firstMatch(in: line, range: lineRange), match.numberOfRanges >= 2 else { return nil }
        let word = (line as NSString).substring(with: match.range(at: 1))
        return keys.contains(word) ? word : nil
    }

    private static let postfixKeyExpression: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"\.([A-Za-z_][A-Za-z0-9_]*)$"#
    )

    /// Consumes Tab, Space, or Enter when it expands a postfix template. Otherwise the text view
    /// keeps the key.
    private func handlePostfixExpansionKey(_ event: NSEvent) -> Bool {
        let settings = postfixExpansionSettings
        guard settings.isEnabled, !settings.templateKeys.isEmpty else {
            return false
        }
        guard event.modifierFlags.isDisjoint(with: [.command, .control, .option, .shift]) else {
            return false
        }
        let matches: Bool
        switch settings.key {
        case .tab:
            matches = event.keyCode == 0x30
        case .space:
            matches = event.keyCode == 0x31
        case .enter:
            matches = event.keyCode == 0x24 || event.keyCode == 0x4C
        }
        guard matches, let textView, !textView.hasActiveSnippetSession else {
            return false
        }
        guard let word = postfixTemplateWord(beforeCaretIn: textView, keys: settings.templateKeys) else {
            return false
        }
        completionMode = .basic
        completionInvocationCount = 1
        isCompletionSelectionExplicit = true
        requestCompletion(
            trigger: .manual, filter: .templates,
            expansion: (key: settings.key, word: word, caret: textView.selectedRange.location)
        )
        return true
    }

    // swiftlint:disable:next cyclomatic_complexity
    private func handleKeyDown(_ event: NSEvent) -> Bool {
        if handleNavigationChoicesKey(event) {
            return true
        }
        if handleLayeredEscapeKey(event) {
            return true
        }
        if handleCodeActionKey(event) {
            return true
        }
        if handleReadOnlyCommandKey(event) {
            return true
        }
        guard isCompletionVisible else {
            // The popup takes precedence; only with it closed do inline keys apply.
            if inlineController.handleKeyDown(event) {
                return true
            }
            if editPredictionController.handleKeyDown(event) {
                return true
            }
            if handlePostfixExpansionKey(event) {
                return true
            }
            return false
        }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])

        switch event.keyCode {
        case 0x7D where modifiers.isEmpty:
            moveCompletionSelection(delta: 1)
            return true
        case 0x7E where modifiers.isEmpty:
            moveCompletionSelection(delta: -1)
            return true
        case 0x79 where modifiers.isEmpty: // Page Down
            moveCompletionSelection(delta: CompletionPanelView.maxVisibleRows - 1, wrapping: false)
            return true
        case 0x74 where modifiers.isEmpty: // Page Up
            moveCompletionSelection(delta: -(CompletionPanelView.maxVisibleRows - 1), wrapping: false)
            return true
        default:
            switch event.keyCode {
            case 0x24, 0x4C, 0x30:
                return handleCompletionAcceptKey(event, modifiers: modifiers)
            default:
                break
            }
        guard modifiers.subtracting(.shift).isEmpty, let characters = event.characters, characters.count == 1 else {
            return false
        }
        return handleCompletionCommitCharacter(characters)
        }
    }

    /// Handles arrow/enter/escape keys while the navigation-choices popup is open.
    private func handleNavigationChoicesKey(_ event: NSEvent) -> Bool {
        guard !navigationChoicesView.isHidden else {
            return false
        }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        switch event.keyCode {
        case 0x7D where modifiers.isEmpty:
            navigationChoicesView.moveSelection(by: 1)
            return true
        case 0x7E where modifiers.isEmpty:
            navigationChoicesView.moveSelection(by: -1)
            return true
        case 0x24 where modifiers.isEmpty, 0x4C where modifiers.isEmpty:
            if let index = navigationChoicesView.selectedIndex {
                chooseNavigationChoice(index)
            }
            return true
        case 0x35:
            hideNavigationChoices()
            return true
        default:
            // Any other key goes to the editor and closes the popup, like a menu.
            hideNavigationChoices()
        }
        return false
    }

    /// Dismisses the topmost layer on Escape: completion, inline, code actions, hints, search, hover.
    private func handleLayeredEscapeKey(_ event: NSEvent) -> Bool {
        guard event.keyCode == 0x35 else {
            return false
        }
            if isCompletionVisible {
                dismissCompletion()
                return true
            }
            if inlineController.isVisible {
                inlineController.dismiss(recordSuppression: true)
                return true
            }
            if editPredictionController.isVisible {
                editPredictionController.cancel()
                return true
            }
            if inlineAssistController.isActive {
                inlineAssistController.cancel()
                return true
            }
            if !codeActionView.isHidden {
                hideCodeActions()
                return true
            }
            if !parameterHintsView.isHidden {
                hideParameterHints()
                return true
            }
            if !workspaceSearchPanelView.isHidden {
                hideWorkspaceSearch()
                return true
            }
            if !hoverWindowView.isHidden {
                hideHover()
                return true
            }
        return false
    }

    /// Handles arrow/enter keys while the code-action popup is open.
    private func handleCodeActionKey(_ event: NSEvent) -> Bool {
        if !codeActionView.isHidden, event.modifierFlags.isDisjoint(with: [.command, .control, .option, .shift]) {
            switch event.keyCode {
            case 0x7D:
                codeActionView.moveSelection(by: 1)
                return true
            case 0x7E:
                codeActionView.moveSelection(by: -1)
                return true
            case 0x24, 0x4C:
                if let action = codeActionView.selectedAction {
                    applyCodeAction(action)
                }
                return true
            default:
                break
            }
        }
        return false
    }

    /// Handles typing into the read-only command filter and starting a read-only command session.
    private func handleReadOnlyCommandKey(_ event: NSEvent) -> Bool {
        if let textView, !textView.isEditable, commandCompletionSettings.isEnabled,
           commandCompletionSettings.readOnlyEnabled {
            if readOnlyFilter != nil, isCompletionVisible {
                if event.keyCode == 0x33 { // Backspace edits the virtual filter.
                    if readOnlyFilter?.isEmpty == false {
                        readOnlyFilter?.removeLast()
                        refilterReadOnlyCommands()
                    }
                    return true
                }
                if let characters = event.characters, characters.count == 1,
                   let scalar = characters.unicodeScalars.first,
                   isCompletionIdentifierScalar(scalar) {
                    readOnlyFilter = (readOnlyFilter ?? "") + characters
                    refilterReadOnlyCommands()
                    return true
                }
            } else if event.characters == "." {
                readOnlyFilter = ""
                commandSession = (triggerStart: textView.selectedRange.location, mode: .readOnly)
                isCompletionSelectionExplicit = true
                requestCompletion(trigger: .manual, commandMode: .readOnly)
                return true
            }
        }
        return false
    }

    /// Handles enter, tab, and statement-finishing keys while the completion popup is open.
    /// Only called for those keys; anything else is a programming error.
    private func handleCompletionAcceptKey(_ event: NSEvent, modifiers: NSEvent.ModifierFlags) -> Bool {
        switch event.keyCode {
        case 0x24 where modifiers.isEmpty, 0x4C where modifiers.isEmpty:
            acceptSelectedCompletion(replacingIdentifier: false)
            return true
        case 0x24 where modifiers == [.command, .shift], 0x4C where modifiers == [.command, .shift]:
            // Complete Current Statement from the lookup: accept the row, then finish the
            // statement. A method with parameters keeps the caret between the parentheses.
            let preserveCaret = selectedCompletionItem?.statementCaretInsideParens == true
            acceptSelectedCompletion(replacingIdentifier: false)
            textView?.completeStatement(preservingCaretInsideParens: preserveCaret)
            return true
        case 0x24 where modifiers == .shift, 0x4C where modifiers == .shift:
            // IntelliJ's Start New Line in the lookup: keep what was typed, close the popup and
            // let the keymap run ⇧⏎ (Start New Line, or a plain line break in other keymaps).
            dismissCompletion()
            return false
        case 0x30 where !modifiers.contains(.shift): // Tab
            acceptSelectedCompletion(replacingIdentifier: true)
            return true
        default:
            return false
        }
    }

    /// `.`, `(` and `;` commit the selected item, IntelliJ style, when the user chose it (manual
    /// invocation or arrow keys) or it is exactly what was typed. Returns `true` when the
    /// character itself was consumed (`(` on a method that already got its parentheses).
    private func handleCompletionCommitCharacter(_ character: String) -> Bool {
        guard [".", "(", ";"].contains(character), let item = selectedCompletionItem else {
            return false
        }
        let prefix = completionPrefix()
        guard isCompletionSelectionExplicit || item.label == prefix else {
            return false
        }
        let insertsParentheses = !item.isSnippet && item.insertText.hasSuffix("()")
        acceptSelectedCompletion(replacingIdentifier: false)
        if character == "(" && insertsParentheses {
            return true
        }
        if character == "." || character == ";", insertsParentheses, item.caretOffset != nil, let textView {
            // A method with parameters left the caret inside `(|)`; `.`/`;` belong after it.
            textView.selectedRange = NSRange(location: textView.selectedRange.location + 1, length: 0)
            hideParameterHints()
        }
        return false
    }

    private func handleTypingEvent(_ event: TextViewTypingEvent) {
        if CompletionLatencyTrace.isEnabled { traceTypedAt = CompletionLatencyTrace.now() }
        switch event {
        case .inserted(let text):
            handleTextInsertion(text)
        case .deletedBackward:
            if inlineController.isVisible { inlineController.dismiss(recordSuppression: false) }
            inlineController.scheduleAfterTyping()
            editPredictionController.scheduleAfterTyping()
            guard let textView, let anchor = completionAnchor else {
                return
            }
            let caret = textView.selectedRange.location
            guard caret >= anchor, let live = liveIdentifierRange(), live.location == anchor else {
                // Deleted past the start of the completed identifier.
                dismissCompletion()
                return
            }
            let afterTriggerCharacter = anchor > 0 && [".", "@", ":"].contains(textView.text(in: NSRange(location: anchor - 1, length: 1)) ?? "")
            if live.length == 0, !afterTriggerCharacter, !isCompletionSelectionExplicit {
                dismissCompletion()
                return
            }
            refilterCompletion()
            requestCompletion(trigger: .idle)
        }
    }

    private func isIdentifierText(_ text: String) -> Bool {
        guard !text.isEmpty else {
            return false
        }
        if text.unicodeScalars.allSatisfy(isCompletionIdentifierScalar) {
            return true
        }
        // A dot inside `{{ }}` continues `$random.uuid`. Elsewhere it starts member access.
        guard text == ".", let textView else {
            return false
        }
        return completionOpensTemplate(caret: textView.selectedRange.location)
    }

    /// Characters that open the popup on their own: member access and annotations.
    private func isCompletionTriggerCharacter(_ text: String) -> Bool {
        if text == "." || text == "@" {
            return true
        }
        if text == ":", let textView {
            let location = textView.selectedRange.location
            return location >= 2 && textView.text(in: NSRange(location: location - 2, length: 1)) == ":"
        }
        return false
    }

    private func shouldTriggerSignatureHelp(for text: String) -> Bool {
        text == "(" || text == ","
    }

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    func handleTextInsertion(_ text: String) {
        if inlineController.isVisible {
            inlineController.noteInserted(text)
        }
        defer {
            if !inlineController.isVisible {
                inlineController.scheduleAfterTyping()
                editPredictionController.scheduleAfterTyping()
            }
        }
        if shouldTriggerSignatureHelp(for: text) {
            requestSignatureHelp()
        } else if text == ")" {
            // A `)` may close a nested call inside the argument list; ask the provider again so
            // only leaving the call (or closing its own `)`) hides the hints.
            requestSignatureHelp()
        }

        if isIdentifierText(text) {
            guard let live = liveIdentifierRange() else {
                return
            }
            if completionAnchor != nil, live.location == completionAnchor {
                refilterCompletion()
                requestCompletion(trigger: .keystroke(text), commandMode: commandSession?.mode)
                return
            }
            // A new identifier: auto-popup unless it's a number literal.
            if isCompletionVisible || completionAnchor != nil {
                hideCompletionPanel()
            }
            if let first = textView?.text(in: NSRange(location: live.location, length: 1))?.unicodeScalars.first,
               CharacterSet.decimalDigits.contains(first) {
                return
            }
            completionMode = .basic
            completionInvocationCount = 0
            isCompletionSelectionExplicit = false
            requestCompletion(trigger: .keystroke(text))
        } else if isCompletionTriggerCharacter(text) {
            hideCompletionPanel()
            completionMode = .basic
            completionInvocationCount = 0
            isCompletionSelectionExplicit = false
            if text == ".", commandCompletionSettings.isEnabled, let textView, textView.isEditable {
                let caret = textView.selectedRange.location
                // A second dot right after an identifier, `)`, `]` or `}` opens command-only
                // completion; a first dot carries commands as a section when enabled.
                if caret >= 2, textView.text(in: NSRange(location: caret - 2, length: 1)) == ".",
                   caret >= 3, let before = textView.text(in: NSRange(location: caret - 3, length: 1)),
                   before.rangeOfCharacter(from: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_$)]}"))) != nil {
                    commandSession = (triggerStart: caret - 2, mode: .dotDot)
                    requestCompletion(trigger: .keystroke(text), commandMode: .dotDot)
                    return
                }
                if commandCompletionSettings.showsSeparateGroup {
                    commandSession = (triggerStart: caret - 1, mode: .singleDot)
                    requestCompletion(trigger: .keystroke(text), commandMode: .singleDot)
                    return
                }
            }
            requestCompletion(trigger: .keystroke(text))
        } else if isCompletionVisible || completionAnchor != nil {
            dismissCompletion()
        }
    }

    // MARK: - Layout Helpers

    /// Places `panel` just below the caret at `location` (or above it when `preferAbove`, or when
    /// there's no room below), clamped inside the visible text area, and brings the overlay to
    /// the front of the text view's fixed overlays.
    private func positionPanel(
        _ panel: NSView, near location: Int, in textView: TextView, size: NSSize = NSSize(width: 240, height: 120), preferAbove: Bool = false
    ) {
        overlayContainer.frame = textView.bounds
        raiseOverlayContainer(in: textView)
        let caret = overlayContainer.convert(textView.caretRectInViewport(at: location), from: textView)
        let bounds = overlayContainer.bounds
        let below = caret.maxY + 2
        let above = caret.minY - 2 - size.height
        var y = preferAbove ? above : below
        if preferAbove, y < bounds.minY {
            y = below
        } else if !preferAbove, below + size.height > bounds.maxY, above >= bounds.minY {
            y = above
        }
        // A tall panel (a command section can add a dozen rows) must stay inside the viewport
        // even when neither side has room for all of it.
        y = min(max(y, bounds.minY + 2), max(bounds.minY + 2, bounds.maxY - size.height - 2))
        let x = min(max(bounds.minX + 2, caret.minX), max(bounds.minX + 2, bounds.maxX - size.width - 2))
        panel.frame = CGRect(origin: CGPoint(x: x, y: y), size: size)
    }

    /// Re-inserting a subview makes AppKit rebuild the parent's sublayer order, which can drop the
    /// sibling Metal canvas's presented drawable (editor turns blank while a popup is up). Only
    /// reorder when the container is not already the front-most subview.
    private func raiseOverlayContainer(in textView: TextView) {
        guard overlayContainer.superview !== textView || textView.subviews.last !== overlayContainer else {
            return
        }
        textView.bringFixedOverlaySubviewToFront(overlayContainer)
    }

    private func updateOverlayVisibility() {
        let hasVisibleChild = !completionPanelView.isHidden
            || !hoverWindowView.isHidden
            || !completionDocumentationView.isHidden
            || !inlineChipView.isHidden
            || !inlineLinesView.isHidden
            || !inlineFirstLineView.isHidden
            || !parameterHintsView.isHidden
            || !codeActionView.isHidden
            || !navigationChoicesView.isHidden
            || !workspaceSearchPanelView.isHidden
            || !editPredictionPreviewView.isHidden
            || !inlineAssistController.bar.isHidden
        overlayContainer.isHidden = !hasVisibleChild
    }
    private func adapterMatchesActiveTextView() -> Bool {
        guard let textView else {
            return false
        }
        if let workbench = adapter as? PenumbraWorkbenchEditorAdapter {
            return workbench.textView === textView
        }
        if let penumbra = adapter as? PenumbraEditorAdapter {
            return penumbra.textView === textView
        }
        return true
    }
}

/// The yellow or red bulb beside the caret line. A click opens the context-action list.
@MainActor
private final class IntentionBulbButton: NSButton {
    var onClick: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        focusRingType = .none
        imagePosition = .imageOnly
        imageScaling = .scaleProportionallyDown
        let symbol = NSImage(systemSymbolName: "lightbulb.fill", accessibilityDescription: "Intention actions")
        image = symbol?.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .regular))
        target = self
        action = #selector(clicked)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func clicked() {
        onClick?()
    }
}

// MARK: - Text change hook via forwarding delegate wrapper

/// Delegate wrapper that forwards editor callbacks to an intelligence controller.
@MainActor
public final class EditorIntelligenceForwardingDelegate: TextViewDelegate {
    private weak var controller: EditorIntelligenceController?
    public weak var userDelegate: TextViewDelegate?

    public init(userDelegate: TextViewDelegate? = nil) {
        self.userDelegate = userDelegate
    }

    func attach(controller: EditorIntelligenceController) {
        self.controller = controller
    }

    public func textViewDidChange(_ textView: TextView) {
        userDelegate?.textViewDidChange(textView)
    }

    public func textView(_ textView: TextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
        // Completion and signature help react to typing through `TextView.addTypingObserver`,
        // which also sees auto-paired characters and works without this delegate.
        userDelegate?.textView(textView, shouldChangeTextIn: range, replacementText: text) ?? true
    }

    public func textViewDidChangeSelection(_ textView: TextView) {
        userDelegate?.textViewDidChangeSelection(textView)
    }

    public func textView(_ textView: TextView,
                         didChangeDistractionFreeChromeVisibility isVisible: Bool,
                         transitionDuration: TimeInterval) {
        userDelegate?.textView(
            textView,
            didChangeDistractionFreeChromeVisibility: isVisible,
            transitionDuration: transitionDuration
        )
    }

    public func textViewDidFinishSyntaxParse(_ textView: TextView) {
        userDelegate?.textViewDidFinishSyntaxParse(textView)
    }

    public func textView(_ textView: TextView, didChangeContent change: TextContentChange) {
        userDelegate?.textView(textView, didChangeContent: change)
    }
}

/// Flipped, click-through container for the intelligence popups: it covers the text view's
/// viewport, but only its visible panels receive mouse events.
@MainActor
final class IntelligenceOverlayView: NSView {
    override var isFlipped: Bool {
        true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }
}
