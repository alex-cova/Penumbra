import Foundation

// The language features that had no generic protocol while Java was the only language with them:
// semantic colours, gutter markers, the Structure outline and the type and call hierarchies. Each
// is a small protocol over plain values so a host draws them without knowing the language; a
// language fills them through `LanguageProviders` and `LanguageServiceRegistry` hands the host the
// provider that owns a document's language. Offsets are UTF-16 unless stated.

// MARK: - Semantic highlighting

/// One identifier's colour class: a UTF-16 range and the theme's highlight name for it
/// (`"type.class"`, `"function.call"`, …).
public struct SemanticHighlight: Sendable, Hashable {
    public let range: Range<Int>
    public let highlightName: String

    public init(range: Range<Int>, highlightName: String) {
        self.range = range
        self.highlightName = highlightName
    }
}

public protocol SemanticTokenProviding: Sendable {
    /// The highlights of `source` in position order, or nil when cancelled or the source cannot be
    /// analysed. Runs off the main actor; the host drops the result if the text moved on.
    func semanticHighlights(forSource source: String) async -> [SemanticHighlight]?

    /// The same for the open document at `documentURL` (nil for an untitled buffer). A provider
    /// that asks a server about the document must use this: a language server only answers for
    /// a document it was told about (`didOpen`), under that URI. The default ignores the URL.
    func semanticHighlights(forSource source: String, documentURL: URL?) async -> [SemanticHighlight]?

    /// The same, handing `interim` what is known before the slower part answers, for a host that
    /// wants colours on the first frames of a file. The default hands over nothing early.
    func semanticHighlights(
        forSource source: String, documentURL: URL?,
        interim: @Sendable ([SemanticHighlight]) async -> Void
    ) async -> [SemanticHighlight]?
}

extension SemanticTokenProviding {
    public func semanticHighlights(forSource source: String, documentURL: URL?) async -> [SemanticHighlight]? {
        await semanticHighlights(forSource: source)
    }

    public func semanticHighlights(
        forSource source: String, documentURL: URL?,
        interim: @Sendable ([SemanticHighlight]) async -> Void
    ) async -> [SemanticHighlight]? {
        await semanticHighlights(forSource: source, documentURL: documentURL)
    }
}

/// Several tiers' colours for one language: `overlay` (a language server) wins wherever it says
/// something, and `base` (the native analysis) keeps the rest. A server that is not ready, or
/// answers nothing, therefore leaves the native colours showing.
struct LayeredSemanticTokenProvider: SemanticTokenProviding {
    let base: any SemanticTokenProviding
    let overlay: any SemanticTokenProviding

    func semanticHighlights(forSource source: String) async -> [SemanticHighlight]? {
        await semanticHighlights(forSource: source, documentURL: nil)
    }

    func semanticHighlights(forSource source: String, documentURL: URL?) async -> [SemanticHighlight]? {
        await semanticHighlights(forSource: source, documentURL: documentURL, interim: { _ in })
    }

    func semanticHighlights(
        forSource source: String, documentURL: URL?,
        interim: @Sendable ([SemanticHighlight]) async -> Void
    ) async -> [SemanticHighlight]? {
        async let upper = overlay.semanticHighlights(forSource: source, documentURL: documentURL)
        let lower = await base.semanticHighlights(forSource: source, documentURL: documentURL)
        if let lower { await interim(lower) }
        guard let above = await upper, !above.isEmpty else { return lower }
        return Self.merge(lower ?? [], under: above)
    }

    /// Both lists are in position order. A base highlight that overlaps one above is dropped, except
    /// that for the same range a finer name of the same class (`type.enum` under `type`) is kept:
    /// a server's kinds are often coarser than the native analysis.
    static func merge(_ lower: [SemanticHighlight], under above: [SemanticHighlight]) -> [SemanticHighlight] {
        var result: [SemanticHighlight] = []
        result.reserveCapacity(lower.count + above.count)
        var next = 0
        for highlight in lower {
            while next < above.count, above[next].range.upperBound <= highlight.range.lowerBound {
                result.append(above[next])
                next += 1
            }
            if next < above.count, above[next].range.lowerBound < highlight.range.upperBound {
                if above[next].range == highlight.range, highlight.highlightName.hasPrefix(above[next].highlightName + ".") {
                    result.append(highlight)
                    next += 1
                }
                continue
            }
            result.append(highlight)
        }
        result.append(contentsOf: above[next...])
        return result
    }
}

// MARK: - Gutter line markers

/// What a line marker says about a declaration. The six kinds are object-oriented concepts any
/// class-based language has; a host maps each to an icon and a click action.
public enum LineMarkerKind: String, CaseIterable, Hashable, Sendable {
    /// A method that implements an abstract or interface method (↑).
    case implementing
    /// A method that overrides a concrete method (↑).
    case overriding
    /// An abstract or interface method, or an interface, that project types implement (↓).
    case implemented
    /// A concrete method that project subclasses override, or a class they extend (↓).
    case overridden
    /// A method that implements an interface method on behalf of a subclass that inherits it (↕).
    case siblingInherited
    /// A call to the method it sits in.
    case recursiveCall
    /// A marker a language or framework layer defines itself: its look, group and actions are in
    /// ``LineMarker/descriptor`` (see ``LineMarkerDescriptor``). Not one of the built-in kinds, so it is not in `allCases`
    /// and has no entry in the Java gutter-icon preferences.
    case extended

    /// The built-in kinds, which the Java preferences list. `extended` markers are listed by their descriptors.
    public static var allCases: [LineMarkerKind] {
        [.implementing, .overriding, .implemented, .overridden, .siblingInherited, .recursiveCall]
    }
}

public struct LineMarker: Sendable {
    public let kind: LineMarkerKind
    /// Set when `kind` is ``LineMarkerKind/extended``: what the marker looks like and how it is identified and toggled.
    public let descriptor: LineMarkerDescriptor?
    /// 1-based line, counted as the editor counts them (`\r\n` is one break).
    public let line: Int
    /// UTF-16 offset of the declaration or call name; Go to Super Method or Go to Implementation
    /// resolved here lands where the marker points.
    public let anchorUTF16Offset: Int
    public let tooltip: String
    /// The provider's own record of the marker, handed back to ``LineMarkerProviding/siblingTargets(of:source:fileURL:documentID:)``.
    public let payload: (any Sendable)?

    init(kind: LineMarkerKind, descriptor: LineMarkerDescriptor?, line: Int, anchorUTF16Offset: Int, tooltip: String, payload: (any Sendable)?) {
        self.kind = kind
        self.descriptor = descriptor
        self.line = line
        self.anchorUTF16Offset = anchorUTF16Offset
        self.tooltip = tooltip
        self.payload = payload
    }

    public init(kind: LineMarkerKind, line: Int, anchorUTF16Offset: Int, tooltip: String, payload: (any Sendable)? = nil) {
        self.kind = kind
        descriptor = nil
        self.line = line
        self.anchorUTF16Offset = anchorUTF16Offset
        self.tooltip = tooltip
        self.payload = payload
    }
}

extension LineMarker {
    /// A marker described by `descriptor` instead of a built-in kind.
    public init(descriptor: LineMarkerDescriptor, line: Int, anchorUTF16Offset: Int, tooltip: String, payload: (any Sendable)? = nil) {
        self.init(kind: .extended, descriptor: descriptor, line: line, anchorUTF16Offset: anchorUTF16Offset, tooltip: tooltip, payload: payload)
    }

    /// Identity used to drop a marker two providers both produced: the descriptor (or built-in kind), the line and the anchor.
    public var identity: String { "\(descriptor?.id.rawValue ?? kind.rawValue)@\(line):\(anchorUTF16Offset)" }
}

public protocol LineMarkerProviding: Sendable {
    /// The markers of `kinds` in `source`, ordered by line, or nil when cancelled or unparsable.
    func lineMarkers(source: String, fileURL: URL?, kinds: Set<LineMarkerKind>) async -> [LineMarker]?

    /// Where a ``LineMarkerKind/siblingInherited`` marker leads. `documentID` stands for a target in
    /// `fileURL` itself.
    func siblingTargets(of marker: LineMarker, source: String, fileURL: URL?, documentID: DocumentID) async -> [Location]

    /// What clicking an ``LineMarkerKind/extended`` marker offers, in order (the first is the default). Built-in kinds keep
    /// their own click behaviour in the host and are not asked. Default: nothing.
    func menu(for marker: LineMarker, source: String, fileURL: URL?, documentID: DocumentID) async -> [LineMarkerMenuItem]
}

public extension LineMarkerProviding {
    func menu(for marker: LineMarker, source: String, fileURL: URL?, documentID: DocumentID) async -> [LineMarkerMenuItem] { [] }
}

// MARK: - Structure

public enum StructureKind: String, Sendable {
    /// A class, interface, enum, record, struct, trait or protocol: anything with members.
    case type
    case field
    case method
    case constructor
    case enumConstant
    case recordComponent
    /// A free function: a top-level `def`, `fn` or `func`, which belongs to no type (F26).
    case function
    /// A module, namespace or package that holds declarations.
    case module
    /// A top-level or local variable or constant that is not a field of a type.
    case variable
}

/// One row of the Structure outline: a declaration with its members.
public struct StructureNode: Sendable, Hashable, Identifiable {
    public let id: String
    public let title: String
    public let kind: StructureKind
    /// The declaration's name, for jumping the caret to it.
    public let nameRange: Range<Int>
    /// The whole declaration, for finding the member the caret is in.
    public let bodyRange: Range<Int>
    public let children: [StructureNode]

    public init(
        id: String, title: String, kind: StructureKind,
        nameRange: Range<Int>, bodyRange: Range<Int>, children: [StructureNode] = []
    ) {
        self.id = id
        self.title = title
        self.kind = kind
        self.nameRange = nameRange
        self.bodyRange = bodyRange
        self.children = children
    }

    /// The deepest node under `self` (itself included) whose body holds `offset`, or `self`.
    public func deepestNode(containing offset: Int) -> StructureNode {
        var best = self
        func visit(_ node: StructureNode) {
            guard node.bodyRange.contains(offset) || node.bodyRange.upperBound == offset else { return }
            best = node
            for child in node.children { visit(child) }
        }
        visit(self)
        return best
    }

    /// The nodes from a root down to the one whose name starts at `offset`, if any.
    public static func path(toNameAt offset: Int, in nodes: [StructureNode]) -> [StructureNode]? {
        for node in nodes {
            if node.nameRange.lowerBound == offset { return [node] }
            if node.bodyRange.contains(offset), let rest = path(toNameAt: offset, in: node.children) {
                return [node] + rest
            }
        }
        return nil
    }
}

public protocol StructureProviding: Sendable {
    /// The innermost type at `utf16Offset` with its members as children (the first top-level type when
    /// the caret is outside every body); nil when there is none or the source does not parse.
    func structure(forSource source: String, atUTF16Offset utf16Offset: Int) async -> StructureNode?

    /// Every top-level type of `source` with its members; nil when it does not parse.
    func allStructure(forSource source: String) async -> [StructureNode]?

    /// The same for a document a language server has to know about: a provider that asks a server
    /// needs the document's identity and synced text, not only a string. `source` is the live text.
    /// Providers that read just the text keep the default, which ignores `document`.
    func structure(forSource source: String, document: Document?, atUTF16Offset utf16Offset: Int) async -> StructureNode?
    func allStructure(forSource source: String, document: Document?) async -> [StructureNode]?
}

public extension StructureProviding {
    func structure(forSource source: String, document: Document?, atUTF16Offset utf16Offset: Int) async -> StructureNode? {
        await structure(forSource: source, atUTF16Offset: utf16Offset)
    }

    func allStructure(forSource source: String, document: Document?) async -> [StructureNode]? {
        await allStructure(forSource: source)
    }
}

// MARK: - Hierarchies

public enum HierarchyItemKind: Sendable, Hashable {
    case classType
    case interfaceType
    case enumType
    case recordType
    case annotationType
    case method
    /// A struct (Go, Rust, Swift, C#) (F26).
    case structType
    /// A trait or protocol-like type that is not drawn as an interface.
    case traitType
    /// A free function (call hierarchy of Python, Rust or Go code).
    case function
}

/// Where a hierarchy item comes from, which decides how it is drawn and whether it can be opened.
public enum HierarchyOrigin: Sendable, Hashable {
    /// The project's own sources.
    case project
    /// A dependency.
    case library
    /// The language runtime or standard library.
    case runtime
    /// A call-hierarchy item that several overloads or receivers could be.
    case ambiguous
}

/// One row of a type or call hierarchy. The tree is built lazily: ask the provider for an item's
/// supertypes, subtypes, callers or callees when it is expanded.
public struct HierarchyItem: Sendable, Hashable, Identifiable {
    /// Unique within one tree: the path from the root down to this item.
    public let id: String
    public let name: String
    /// Package or declaring type, shown after the name.
    public let detail: String
    public let kind: HierarchyItemKind
    public let origin: HierarchyOrigin
    /// A short tag drawn after the row for items that are not the project's (`"jar"`, `"JDK"`), in the
    /// language's own words; nil for none.
    public let badge: String?
    /// The provider's own record, handed back to it. Not part of equality.
    public let payload: (any Sendable)?

    public init(
        id: String, name: String, detail: String = "", kind: HierarchyItemKind,
        origin: HierarchyOrigin, badge: String? = nil, payload: (any Sendable)? = nil
    ) {
        self.id = id
        self.name = name
        self.detail = detail
        self.kind = kind
        self.origin = origin
        self.badge = badge
        self.payload = payload
    }

    public static func == (lhs: HierarchyItem, rhs: HierarchyItem) -> Bool {
        lhs.id == rhs.id && lhs.name == rhs.name && lhs.detail == rhs.detail
            && lhs.kind == rhs.kind && lhs.origin == rhs.origin && lhs.badge == rhs.badge
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

/// Where a hierarchy item is declared, ready to open.
public struct HierarchyLocation: Sendable, Equatable {
    public let url: URL?
    public let range: TextRange

    public init(url: URL?, range: TextRange) {
        self.url = url
        self.range = range
    }
}

/// Which of the project's classes a subtype search looks at (IntelliJ's hierarchy scope).
public enum HierarchyScope: String, CaseIterable, Sendable, Identifiable {
    /// Production and test sources.
    case all
    /// Production sources only.
    case production
    /// Test sources only.
    case tests

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .all: return "All"
        case .production: return "Production"
        case .tests: return "Tests"
        }
    }
}

public protocol TypeHierarchyProviding: Sendable {
    /// The type at `utf16Offset` of `source`, else the type the caret is inside; nil outside a type.
    func rootItem(source: String, fileURL: URL?, utf16Offset: Int) async -> HierarchyItem?
    func supertypes(of item: HierarchyItem, file: URL?) async -> [HierarchyItem]
    /// The project's own subtypes; a scan, so only for an explicit request.
    func subtypes(of item: HierarchyItem, file: URL?) async -> [HierarchyItem]
    /// ``subtypes(of:file:)`` limited to the classes in `scope`. A provider that cannot tell test
    /// sources from production ones answers with all of them.
    func subtypes(of item: HierarchyItem, file: URL?, scope: HierarchyScope) async -> [HierarchyItem]
    func location(of item: HierarchyItem, file: URL?) async -> HierarchyLocation?
}

public extension TypeHierarchyProviding {
    func subtypes(of item: HierarchyItem, file: URL?, scope: HierarchyScope) async -> [HierarchyItem] {
        await subtypes(of: item, file: file)
    }
}

public protocol CallHierarchyProviding: Sendable {
    /// The method at `utf16Offset` of `source`; nil when there is none.
    func rootItem(source: String, fileURL: URL?, utf16Offset: Int) async -> HierarchyItem?
    func callers(of item: HierarchyItem, file: URL?) async -> [HierarchyItem]
    /// ``callers(of:file:)`` limited to calls in the sources `scope` names. A provider that cannot
    /// tell test sources from production ones answers with all of them.
    func callers(of item: HierarchyItem, file: URL?, scope: HierarchyScope) async -> [HierarchyItem]
    func callees(of item: HierarchyItem, file: URL?) async -> [HierarchyItem]
    func location(of item: HierarchyItem, file: URL?) async -> HierarchyLocation?
}

public extension CallHierarchyProviding {
    func callers(of item: HierarchyItem, file: URL?, scope: HierarchyScope) async -> [HierarchyItem] {
        await callers(of: item, file: file)
    }
}
