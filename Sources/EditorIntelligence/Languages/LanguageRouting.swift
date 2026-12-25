import Foundation

// One small dispatcher per single-slot feature of `EditorIntelligenceServices`. Each picks the
// providers of the services claiming the document's language (see `LanguageServiceRegistry` for how
// services that share a language combine) and answers like a provider that has nothing to say when
// no service claims it. They hold no state of their own.

struct RoutedFormatting: FormattingProviding {
    let registry: LanguageServiceRegistry

    private func provider(for document: Document) -> (any FormattingProviding)? {
        registry.readyServices(for: document.languageIdentifier, feature: .formatting)
            .compactMap(\.providers.formatting)
            .first { $0.supportsFormatting(document) }
    }

    func supportsFormatting(_ document: Document) -> Bool {
        provider(for: document) != nil
    }

    func formatDocument(_ document: Document) async -> [TextEdit] {
        guard let provider = provider(for: document) else { return [] }
        return await provider.formatDocument(document)
    }

    func formatSelection(in document: Document, range: TextRange) async -> [TextEdit] {
        guard let provider = provider(for: document) else { return [] }
        return await provider.formatSelection(in: document, range: range)
    }

    func formatSelections(in document: Document, ranges: [TextRange]) async -> [TextEdit] {
        guard let provider = provider(for: document) else {
            return []
        }
        return await provider.formatSelections(in: document, ranges: ranges)
    }
}

struct RoutedSignatureHelp: SignatureHelpProviding {
    let registry: LanguageServiceRegistry

    func signatureHelp(for document: Document, at position: TextPosition) async -> ParameterHintsModel? {
        for provider in registry.readyServices(for: document.languageIdentifier, feature: .signatureHelp).compactMap(\.providers.signatureHelp) {
            if let model = await provider.signatureHelp(for: document, at: position) { return model }
        }
        return nil
    }
}

struct RoutedCodeActions: CodeActionProviding {
    let registry: LanguageServiceRegistry

    func codeActions(for document: Document, at position: TextPosition, diagnostics: [Diagnostic]) async -> [CodeAction] {
        var actions: [CodeAction] = []
        for provider in registry.readyServices(for: document.languageIdentifier, feature: .codeActions).compactMap(\.providers.codeActions) {
            actions += await provider.codeActions(for: document, at: position, diagnostics: diagnostics)
        }
        return actions
    }

    func bulb(for document: Document, at position: TextPosition, diagnostics: [Diagnostic]) async -> CodeActionBulb {
        var found = CodeActionBulb.none
        for provider in registry.readyServices(for: document.languageIdentifier, feature: .codeActions).compactMap(\.providers.codeActions) {
            switch await provider.bulb(for: document, at: position, diagnostics: diagnostics) {
            case .quickFix: return .quickFix
            case .intention: found = .intention
            case .none: break
            }
        }
        return found
    }
}

struct RoutedRename: RenameProviding {
    let registry: LanguageServiceRegistry

    func prepareRename(_ context: NavigationContext) async -> RenameTarget? {
        await registry.owner(of: context.document.languageIdentifier, feature: .rename, \.rename)?.prepareRename(context)
    }

    func rename(_ context: NavigationContext, to newName: String) async throws -> RenamePlan {
        guard let provider = registry.owner(of: context.document.languageIdentifier, feature: .rename, \.rename) else {
            throw LanguageRoutingError(languageIdentifier: context.document.languageIdentifier, feature: "rename")
        }
        return try await provider.rename(context, to: newName)
    }
}

struct RoutedRefactoring: RefactoringProviding {
    let registry: LanguageServiceRegistry

    func availableRefactorings(_ context: RefactoringContext) async -> [RefactoringDescriptor] {
        guard let provider = registry.owner(of: context.document.languageIdentifier, feature: .refactoring, \.refactoring) else { return [] }
        return await provider.availableRefactorings(context)
    }

    func plan(
        _ id: RefactoringID, context: RefactoringContext, parameters: [String: String]
    ) async throws -> WorkspaceEditPlan {
        guard let provider = registry.owner(of: context.document.languageIdentifier, feature: .refactoring, \.refactoring) else {
            throw LanguageRoutingError(languageIdentifier: context.document.languageIdentifier, feature: "refactoring")
        }
        return try await provider.plan(id, context: context, parameters: parameters)
    }
}

struct RoutedCodeGeneration: CodeGenerationProviding {
    let registry: LanguageServiceRegistry

    func generationMenu(_ context: RefactoringContext) async -> CodeGenerationMenu? {
        await registry.owner(of: context.document.languageIdentifier, feature: .codeGeneration, \.codeGeneration)?.generationMenu(context)
    }

    func generate(
        _ kind: CodeGenerationKind, fieldNames: [String], context: RefactoringContext
    ) async -> WorkspaceEditPlan {
        guard let provider = registry.owner(of: context.document.languageIdentifier, feature: .codeGeneration, \.codeGeneration) else {
            return WorkspaceEditPlan(blockingError: "Generate is not available for this language.", title: "Generate")
        }
        return await provider.generate(kind, fieldNames: fieldNames, context: context)
    }
}

struct RoutedSymbolReference: SymbolReferenceProviding {
    let registry: LanguageServiceRegistry

    func symbolReference(for document: Document, at position: TextPosition) async -> String? {
        await registry.owner(of: document.languageIdentifier, feature: .symbolReference, \.symbolReference)?
            .symbolReference(for: document, at: position)
    }
}

struct RoutedBreadcrumbs: BreadcrumbProviding {
    let registry: LanguageServiceRegistry

    func breadcrumbs(for document: Document) async -> [BreadcrumbSegment]? {
        await registry.owner(of: document.languageIdentifier, feature: .breadcrumbs, \.breadcrumbs)?.breadcrumbs(for: document)
    }
}

struct RoutedInlayHints: InlayHintProviding {
    let registry: LanguageServiceRegistry

    func inlayHints(for document: Document, in range: TextRange) async -> [InlayHint] {
        guard let provider = registry.owner(of: document.languageIdentifier, feature: .inlayHints, \.inlayHints) else { return [] }
        guard let key = SharedContentKey(document) else { return await provider.inlayHints(for: document, in: range) }
        let asked = SharedHintCoverage(lower: range.start.utf16Offset, upper: range.end.utf16Offset)
        return await registry.shared.inlayHints.value(
            for: key,
            coverage: asked,
            serves: { $0.serve(asked, from: $1) },
            joins: { $0.contains(asked) },
            keep: { !$0.isEmpty },
            compute: { await provider.inlayHints(for: document, in: range) }
        )
    }

    func invalidateSharedInlayHints() {
        registry.shared.inlayHints.invalidate()
    }

    func resolveInlayTooltip(for hint: InlayHint, in document: Document) async -> String? {
        guard let provider = registry.owner(of: document.languageIdentifier, feature: .inlayHints, \.inlayHints) else { return nil }
        return await provider.resolveInlayTooltip(for: hint, in: document)
    }

    func resolveInlayEdits(for hint: InlayHint, in document: Document) async -> [TextEdit] {
        guard let provider = registry.owner(of: document.languageIdentifier, feature: .inlayHints, \.inlayHints) else { return [] }
        return await provider.resolveInlayEdits(for: hint, in: document)
    }

    func activateInlayHintPart(_ part: InlayHintLabelPart, of hint: InlayHint, in document: Document) async -> InlayHintActivation {
        guard let provider = registry.owner(of: document.languageIdentifier, feature: .inlayHints, \.inlayHints) else { return .unhandled }
        return await provider.activateInlayHintPart(part, of: hint, in: document)
    }
}

struct RoutedCodeVision: CodeVisionProviding {
    let registry: LanguageServiceRegistry

    func codeVisionAnchors(for document: Document) async -> [Int] {
        guard let provider = registry.owner(of: document.languageIdentifier, feature: .codeVision, \.codeVision) else { return [] }
        return await provider.codeVisionAnchors(for: document)
    }

    func codeVision(for document: Document, anchors: [Int]) async -> [CodeVisionLens] {
        guard let provider = registry.owner(of: document.languageIdentifier, feature: .codeVision, \.codeVision) else { return [] }
        guard let key = SharedContentKey(document) else { return await provider.codeVision(for: document, anchors: anchors) }
        let asked = Set(anchors)
        return await registry.shared.codeVision.value(
            for: key,
            coverage: anchors,
            serves: { covered, lenses in
                asked.isSubset(of: covered) ? lenses.filter { asked.contains($0.utf16Offset) } : nil
            },
            joins: { asked.isSubset(of: $0) },
            // Labels still being counted come back empty; those are asked for again.
            keep: { !$0.isEmpty && $0.allSatisfy { !$0.entries.isEmpty } },
            compute: { await provider.codeVision(for: document, anchors: anchors) }
        )
    }

    func invalidateSharedCodeVision() {
        registry.shared.codeVision.invalidate()
    }

    func activateCodeVisionEntry(_ entry: CodeVisionEntry, atAnchor anchor: Int, in document: Document) async -> CodeVisionActivation {
        guard let provider = registry.owner(of: document.languageIdentifier, feature: .codeVision, \.codeVision) else { return .unhandled }
        return await provider.activateCodeVisionEntry(entry, atAnchor: anchor, in: document)
    }
}
