import EditorIntelligence
import LanguageServerProtocol

/// Which ``LanguageFeature``s a server advertised in `ServerCapabilities`.
public enum LSPServerCapabilities {
    public static func features(in capabilities: ServerCapabilities) -> Set<LanguageFeature> {
        var features: Set<LanguageFeature> = []
        if capabilities.completionProvider != nil { features.insert(.completion) }
        if enabled(capabilities.hoverProvider) { features.insert(.hover) }
        if capabilities.signatureHelpProvider != nil { features.insert(.signatureHelp) }
        if enabled(capabilities.definitionProvider) { features.insert(.definition) }
        if enabled(capabilities.implementationProvider) { features.insert(.implementation) }
        if enabled(capabilities.typeDefinitionProvider) { features.insert(.typeDefinition) }
        if enabled(capabilities.referencesProvider) { features.insert(.references) }
        if enabled(capabilities.renameProvider) { features.insert(.rename) }
        if enabled(capabilities.codeActionProvider) { features.insert(.codeActions) }
        if enabled(capabilities.documentFormattingProvider) || enabled(capabilities.documentRangeFormattingProvider) {
            features.insert(.formatting)
        }
        // `diagnosticProvider` is only the pull request. SourceKit-LSP does not advertise it and
        // pushes `textDocument/publishDiagnostics` instead, so the feature stays available either way.
        // A server that never pushes contributes an empty list.
        features.insert(.diagnostics)
        if capabilities.semanticTokensProvider != nil { features.insert(.semanticTokens) }
        if enabled(capabilities.inlayHintProvider) { features.insert(.inlayHints) }
        if capabilities.codeLensProvider != nil { features.insert(.codeVision) }
        if enabled(capabilities.documentSymbolProvider) { features.insert(.structure) }
        if enabled(capabilities.callHierarchyProvider) { features.insert(.callHierarchy) }
        if enabled(capabilities.typeHierarchyProvider) { features.insert(.typeHierarchy) }
        return features
    }

    public static func resolvesCompletionItems(_ capabilities: ServerCapabilities) -> Bool {
        capabilities.completionProvider?.resolveProvider == true
    }

    /// Whether the server resolves a lens that came without its command (`codeLens/resolve`).
    public static func resolvesCodeLenses(_ capabilities: ServerCapabilities) -> Bool {
        capabilities.codeLensProvider?.resolveProvider == true
    }

    /// Whether the server declared `command` in `executeCommandProvider`: a command it runs itself,
    /// as opposed to one only its own editor extension defines.
    public static func executes(_ command: String, _ capabilities: ServerCapabilities) -> Bool {
        capabilities.executeCommandProvider?.commands.contains(command) == true
    }

    public static func supportsWorkspaceSymbols(_ capabilities: ServerCapabilities) -> Bool {
        enabled(capabilities.workspaceSymbolProvider)
    }

    public static func supports(_ feature: LanguageFeature, _ capabilities: ServerCapabilities) -> Bool {
        features(in: capabilities).contains(feature)
    }

    /// Whether the server advertised `diagnosticProvider` (LSP 3.17 pull diagnostics via
    /// `textDocument/diagnostic`). Push-only servers omit this and deliver diagnostics through
    /// `textDocument/publishDiagnostics` instead.
    public static func supportsPullDiagnostics(_ capabilities: ServerCapabilities) -> Bool {
        capabilities.diagnosticProvider != nil
    }

    /// The `textDocumentSync` kind the server declared (`TextDocumentSyncOptions.change`, or the
    /// bare kind). Nil when the server said nothing: the client treats that as full sync and
    /// never sends ranges it cannot prove the server applies.
    public static func textDocumentSyncKind(in capabilities: ServerCapabilities) -> TextDocumentSyncKind? {
        switch capabilities.textDocumentSync {
        case .none:
            return nil
        case .optionA(let options):
            return options.change
        case .optionB(let kind):
            return kind
        }
    }

    private static func enabled<Options: Sendable>(_ value: TwoTypeOption<Bool, Options>?) -> Bool {
        switch value {
        case .none: return false
        case .optionA(let flag): return flag
        case .optionB: return true
        }
    }

    private static func enabled<Options: Sendable, Registration: Sendable>(
        _ value: ThreeTypeOption<Bool, Options, Registration>?
    ) -> Bool {
        switch value {
        case .none: return false
        case .optionA(let flag): return flag
        case .optionB, .optionC: return true
        }
    }
}
