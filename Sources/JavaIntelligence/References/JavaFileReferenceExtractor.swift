import Foundation

/// Resolves every identifier of one file once and keeps the answers (`JavaFileReferences`), instead of resolving the
/// file again for each symbol somebody asks about. It makes the same decisions as ``JavaFileUsageResolver`` (the
/// session, the classifier, the resolution of a method reference are the same code), so a search over stored answers
/// equals a search over the file; `JavaReferenceGraphParityTests` holds that.
enum JavaFileReferenceExtractor {
    /// A file with more lines than this is not extracted: resolving every identifier of it would take longer than
    /// the searches it would save, and searches still resolve it on demand.
    static let maxLines = 6_000

    /// `nil` when the file cannot be stored: it does not parse cleanly (a broken file keeps being answered on demand,
    /// from whatever tree it gives), it is too long, or the work was cancelled.
    static func extract(source: String, url: URL, environment: JavaReferenceEnvironment) async -> JavaFileReferences? {
        guard let parsed = JavaSyntaxParser().parse(source) else { return nil }
        let newlines = parsed.sourceBytes.reduce(0) { $0 + ($1 == 10 ? 1 : 0) }
        guard newlines <= maxLines else { return nil }

        // A file that does not parse is read through its sound members only: the damaged ones are blanked, and what
        // they declare taints the names it shares with the rest (see `JavaTolerantSource`).
        var tree = parsed
        var source = source
        var damaged: [Range<Int>] = []
        var tainted = Set<String>()
        if parsed.rootNode.hasError {
            guard let tolerant = JavaTolerantSource.make(source: source, tree: parsed) else { return nil }
            tree = tolerant.tree
            source = tolerant.source
            damaged = tolerant.damaged
            tainted = tolerant.taintedNames
        }

        let file = JavaSourceStubBuilder.build(tree: tree, url: url)
        var surface = JavaDeclarationSurface.of(file)
        if !damaged.isEmpty {
            // What the damaged part declares is unknown, so each of its names reads as changed (every file that
            // mentions one is looked at again) and so does the surface; the same again when the file parses.
            let marker = JavaContentHash.of("damaged")
            for name in tainted { surface.declarations[name, default: 0] ^= marker }
            surface.surfaceHash ^= marker
        }
        let gate = JavaDecompileGate(policy: .denied)
        let nodes = candidateNodes(in: tree)

        var taintedRanges: [Range<Int>] = []
        let references: [JavaStoredReference]? = await environment.withScope(for: url) {
            var result: [JavaStoredReference] = []
            var seen = Set<String>()
            func add(_ symbol: String, _ node: SyntaxNode, _ kind: JavaUsage.Kind, _ confidence: JavaUsage.Confidence) {
                // One record per (symbol, identifier): the first resolution wins, as it does in a search.
                guard seen.insert("\(symbol)@\(node.startByte)").inserted else { return }
                result.append(JavaStoredReference(
                    symbol: symbol, byteStart: node.startByte, byteLength: node.endByte - node.startByte,
                    kind: kind, confidence: confidence))
            }
            for node in nodes {
                if Task.isCancelled { return nil }
                if !tainted.isEmpty, tainted.contains(node.text) {
                    // Maybe declared in the damaged part: not stored, resolved on demand like the part itself.
                    taintedRanges.append(node.byteRange)
                    continue
                }
                let session = JavaNavigationSession(
                    source: source, fileURL: url, tree: tree, byteOffset: node.startByte, fileStubs: file,
                    index: environment.index, jdkHome: environment.jdkHome, cacheRoot: environment.cacheRoot,
                    openBuffer: environment.openBuffer, decompile: gate)

                // `Foo::bar`: the name after `::` is not something the classifier understands.
                if node.type == "identifier", let parent = node.parent, parent.type == "method_reference",
                   parent.namedChildren.last?.byteRange == node.byteRange, parent.namedChildCount > 1 {
                    let ids = await JavaFileUsageResolver.methodReferenceIDs(node, reference: parent, session: session)
                    for id in ids {
                        if let key = JavaSymbolKey.key(for: id) { add(key, node, .methodReference, ids.count > 1 ? .ambiguous : .exact) }
                    }
                    continue
                }
                guard let reference = JavaReferenceClassifier.classify(token: node) else { continue }
                let resolved = await session.resolveReference(token: node, reference: reference)
                for match in resolved.ids {
                    if let key = JavaSymbolKey.key(for: match.id) { add(key, node, match.kind, match.confidence) }
                }
                // A type's own constructor declarations count as declarations of the type.
                if case .declaration = reference, let parent = node.parent,
                   parent.type == "constructor_declaration" || parent.type == "compact_constructor_declaration",
                   let owner = session.context.enclosingTypeQualifiedNames.first {
                    add("T|\(owner)", node, .declaration, .exact)
                }
                if resolved.receiverUnknown {
                    switch reference {
                    case .methodCall: add(JavaSymbolKey.ambiguousMethod(node.text), node, .call, .ambiguous)
                    case .fieldAccess: add(JavaSymbolKey.ambiguousField(node.text), node, .read, .ambiguous)
                    default: break
                    }
                }
            }
            return result
        }
        guard let references, !Task.isCancelled else { return nil }
        return JavaFileReferences(
            references: references.sorted { $0.byteStart != $1.byteStart ? $0.byteStart < $1.byteStart : $0.symbol < $1.symbol },
            declarations: surface.declarations, surfaceHash: surface.surfaceHash, hierarchyHash: surface.hierarchyHash, hierarchy: surface.hierarchy,
            contentHash: JavaContentHash.of(parsed.sourceBytes), damaged: Self.merged(damaged + taintedRanges))
    }

    private static func merged(_ ranges: [Range<Int>]) -> [Range<Int>] {
        var result: [Range<Int>] = []
        for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) where !range.isEmpty {
            if let last = result.last, range.lowerBound <= last.upperBound {
                result[result.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else {
                result.append(range)
            }
        }
        return result
    }

    /// Every identifier and type identifier outside `package` declarations, plus the `this`/`super` keywords of
    /// explicit constructor calls (which name a constructor).
    private static func candidateNodes(in tree: JavaSyntaxTree) -> [SyntaxNode] {
        var nodes: [SyntaxNode] = []
        var stack = [tree.rootNode]
        while let node = stack.popLast() {
            if node.type == "package_declaration" { continue }
            switch node.type {
            case "identifier", "type_identifier":
                nodes.append(node)
            case "explicit_constructor_invocation":
                if let keyword = node.children.first, keyword.type == "this" || keyword.type == "super" { nodes.append(keyword) }
                stack.append(contentsOf: node.children)
            default:
                stack.append(contentsOf: node.children)
            }
        }
        return nodes.sorted { $0.startByte < $1.startByte }
    }
}
