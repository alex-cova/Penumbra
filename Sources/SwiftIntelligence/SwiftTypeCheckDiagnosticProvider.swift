import EditorIntelligence
import Foundation

/// The few type errors the text alone proves, for a window without SourceKit-LSP: a member a
/// project type does not have, and argument labels none of its methods or initializers take.
///
/// A false error on valid code is worse than a missed one, so every doubt means silence. A type is
/// checked only when the project declares it once, at the top level, with no generics, macros or
/// wrappers that could add members, and every protocol and superclass it names is the project's own
/// or one whose additions are known. The receiver's type must be written next to its name (an
/// annotation or a constructor call). SDK types, dependencies and free functions, which the SDK can
/// overload, are never judged.
public struct SwiftTypeCheckDiagnosticProvider: DiagnosticProvider {
    public let name = "swift-check"

    private let index: SwiftIndex
    /// True while a language server reports the compiler's own diagnostics, which would repeat these.
    private let isSuppressed: @Sendable () -> Bool

    public init(index: SwiftIndex, isSuppressed: @escaping @Sendable () -> Bool = { false }) {
        self.index = index
        self.isSuppressed = isSuppressed
    }

    private static let maximumUses = 4_000

    public func diagnostics(for document: Document) async -> [Diagnostic] {
        guard !isSuppressed(), document.languageIdentifier == SwiftAnalysis.languageIdentifier,
              let url = document.url?.standardizedFileURL,
              let parsed = await SwiftAnalysis.parse(document: document) else { return [] }
        let source = document.contentSnapshot.text ?? document.substring(utf16Offset: 0, length: document.contentSnapshot.utf16Length)
        // A project that is not fully read could be missing the extension that declares a member, and
        // a branch of `#if` the compiler skips may name things that do not exist in this build.
        guard parsed.model.errors.isEmpty, !source.contains("#if"),
              await !index.isBuilding, await index.oversizedFiles.isEmpty, await index.contains(url) else { return [] }
        await index.noteOpenDocument(url: url, text: source)

        var check = Check(index: index, model: parsed.model, bytes: Array(source.utf8), url: url)
        var result: [Diagnostic] = []
        for use in parsed.model.uses.prefix(Self.maximumUses) {
            if Task.isCancelled { return [] }
            guard let finding = await check.finding(for: use) else { continue }
            result.append(Diagnostic(
                severity: .error, message: finding.message, range: parsed.text.range(bytes: use.bytes),
                source: name, code: finding.code))
        }
        return result
    }
}

private struct Check {
    struct Finding {
        var message: String
        var code: String
    }

    private struct Surface {
        var kind: SwiftFileModel.Kind
        /// Members of the type, its extensions, and everything it inherits or conforms to.
        var members: [SwiftFileModel.Declaration]
        /// Initializers written inside the type's own braces.
        var bodyInitializers: Int
        var conformsToDecodable: Bool
    }

    let index: SwiftIndex
    let model: SwiftFileModel
    let bytes: [UInt8]
    let url: URL
    private var surfaces: [String: Surface?] = [:]

    init(index: SwiftIndex, model: SwiftFileModel, bytes: [UInt8], url: URL) {
        self.url = url
        self.index = index
        self.model = model
        self.bytes = bytes
    }

    /// Apple's modules. A project that declares a type under one of their names gets its own.
    private static let systemModules: Set<String> = [
        "Swift", "Foundation", "SwiftUI", "AppKit", "UIKit", "Combine", "Observation", "XCTest", "Testing", "os",
        "OSLog", "Dispatch", "CoreGraphics", "QuartzCore", "CoreText", "CryptoKit", "UniformTypeIdentifiers",
    ]

    /// Protocols whose conformance adds only members listed in `implicitMembers`.
    private static let knownProtocols: Set<String> = [
        "Sendable", "Equatable", "Hashable", "Codable", "Encodable", "Decodable", "Identifiable", "CaseIterable",
    ]
    private static let implicitMembers: Set<String> = [
        "self", "init", "Type", "Protocol", "hashValue", "hash", "encode", "id", "allCases",
        // Associated and synthesized types of the conformances above.
        "ID", "AllCases", "CodingKeys",
    ]
    private static let harmlessAttributes: Set<String> = [
        "MainActor", "available", "frozen", "unchecked", "preconcurrency", "discardableResult", "inlinable",
        "usableFromInline", "objc", "nonobjc", "ViewBuilder", "Sendable", "escaping", "backDeployed",
        "Published", "State", "Binding", "Environment", "EnvironmentObject", "StateObject", "ObservedObject",
        "AppStorage", "SceneStorage", "FocusState", "ObservationIgnored", "Test", "Suite", "nonisolated",
    ]
    /// Names that often mean a generic parameter or an associated type of a type this cannot see.
    private static let ambiguousNames: Set<String> = [
        "Element", "Body", "Index", "Key", "Value", "ID", "Iterator", "Output", "Failure", "Input", "State",
        "Context", "Coordinator", "Configuration",
    ]

    mutating func finding(for use: SwiftFileModel.Use) async -> Finding? {
        switch use.role {
        case .member(let chain):
            guard chain.steps.isEmpty, let receiver = await receiver(of: chain.base, at: use.bytes.lowerBound) else {
                return nil
            }
            return await memberFinding(use, on: receiver.type, isMetatype: receiver.isMetatype)
        case .value, .type:
            guard use.isCall, model.binding(named: use.name, at: use.bytes.lowerBound) == nil else { return nil }
            // A member shadows every global of its name, so a bare call to one can only mean it.
            if let type = model.enclosingTypes(at: use.bytes.lowerBound).last,
               type.members.contains(where: { $0.name == use.name && $0.kind == .function }) {
                guard let surface = await surface(of: type.name) else { return nil }
                let named = surface.members.filter { $0.name == use.name }
                guard named.allSatisfy({ $0.kind == .function }) else { return nil }
                return labelFinding(use, candidates: named, what: "\(type.name).\(use.name)")
            }
            guard !enclosingTypeHasMember(named: use.name, at: use.bytes.lowerBound) else { return nil }
            return await initializerFinding(use, type: use.name)
        case .implicitMember:
            return nil
        }
    }

    // MARK: The receiver

    private mutating func receiver(of base: SwiftChain.Base, at byte: Int) async -> (type: String, isMetatype: Bool)? {
        switch base {
        case .selfValue:
            guard let type = model.enclosingTypes(at: byte).last else { return nil }
            return (type.name, false)
        case .name(let name, let at):
            if let binding = model.binding(named: name, at: at) {
                guard binding.symbolKind == .parameter || binding.symbolKind == .local,
                      let type = binding.typeName ?? Self.constructed(by: binding.source),
                      isWritten(type, after: binding.nameBytes) else { return nil }
                return (type, false)
            }
            // A property of the type around it, else a global of this file (`main.swift` is full of them).
            if let property = model.enclosingTypes(at: at).last?.members.first(where: {
                $0.kind == .property && $0.name == name
            }) ?? (enclosingTypeHasMember(named: name, at: at) ? nil
                : model.topLevelDeclarations(named: name).first { $0.kind == .property }) {
                guard let type = property.typeName ?? Self.constructed(by: property.valueChain),
                      isWritten(type, after: property.nameBytes) else { return nil }
                return (type, false)
            }
            // A bare type name, when no value of that name is in reach.
            guard model.enclosingTypes(at: at).isEmpty || !enclosingTypeHasMember(named: name, at: at),
                  model.topLevelDeclarations(named: name).allSatisfy({ $0.kind.isNominalType }),
                  await index.topLevel(named: name, visibleFrom: nil).allSatisfy({ $0.declaration.kind.isNominalType })
            else { return nil }
            return (name, true)
        default:
            return nil
        }
    }

    /// `Type` for the value `Type(…)`.
    private static func constructed(by chain: SwiftChain?) -> String? {
        guard let chain, chain.steps.count == 1, case .call = chain.steps[0] else { return nil }
        switch chain.base {
        case .name(let name, _): return name
        case .metatype(let name): return name
        default: return nil
        }
    }

    private func enclosingTypeHasMember(named name: String, at byte: Int) -> Bool {
        model.enclosingTypes(at: byte).contains { type in type.members.contains { $0.name == name } }
    }

    /// Whether the text after a name states `type` outright: `name: Type` or `name = Type(…)`, with
    /// nothing after it that could turn the value into something else (`?`, `.member`, an operator).
    private func isWritten(_ type: String, after name: Range<Int>) -> Bool {
        var at = name.upperBound
        func skipSpaces() {
            while at < bytes.count, bytes[at] == 0x20 || bytes[at] == 0x09 { at += 1 }
        }
        func take(_ text: String) -> Bool {
            skipSpaces()
            let wanted = Array(text.utf8)
            guard at + wanted.count <= bytes.count, Array(bytes[at..<at + wanted.count]) == wanted else { return false }
            at += wanted.count
            return true
        }
        let isAnnotation = take(":")
        if isAnnotation {
            guard take(type) else { return false }
        } else {
            guard take("="), take(type), at < bytes.count, bytes[at] == UInt8(ascii: "("),
                  let end = closingParenthesis(from: at) else { return false }
            at = end + 1
        }
        skipSpaces()
        guard at < bytes.count else { return true }
        let allowed: [UInt8] = [0x0A, 0x0D, UInt8(ascii: ";"), UInt8(ascii: "}")]
        if allowed.contains(bytes[at]) {
            // A chain or an operator can continue on the next line.
            var next = at
            while next < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[next]) { next += 1 }
            return next >= bytes.count || !".?+-*/&|<>=!".utf8.contains(bytes[next])
        }
        return isAnnotation && [UInt8(ascii: ","), UInt8(ascii: ")"), UInt8(ascii: "="), UInt8(ascii: "{")].contains(bytes[at])
    }

    /// The `)` matching the `(` at `open`. Nil for text this would have to lex to count brackets in:
    /// a comment, or a string with an interpolation, a multi-line or a raw delimiter.
    private func closingParenthesis(from open: Int) -> Int? {
        var depth = 0
        var at = open
        let limit = min(bytes.count, open + 2_000)
        while at < limit {
            switch bytes[at] {
            case UInt8(ascii: "("): depth += 1
            case UInt8(ascii: ")"):
                depth -= 1
                if depth == 0 { return at }
            case UInt8(ascii: "\""):
                guard let end = closingQuote(from: at, limit: limit) else { return nil }
                at = end
            case UInt8(ascii: "#"): return nil
            case UInt8(ascii: "/"):
                // A comment, or what may open a regular expression.
                return nil
            default: break
            }
            at += 1
        }
        return nil
    }

    private func closingQuote(from open: Int, limit: Int) -> Int? {
        // `"""` opens a multi-line string; `""` followed by anything else is an empty one.
        if open + 2 < limit, bytes[open + 1] == UInt8(ascii: "\""), bytes[open + 2] == UInt8(ascii: "\"") { return nil }
        var at = open + 1
        while at < limit {
            switch bytes[at] {
            case UInt8(ascii: "\""): return at
            case UInt8(ascii: "\\"):
                if at + 1 < limit, bytes[at + 1] == UInt8(ascii: "(") { return nil }
                at += 1
            case 0x0A: return nil
            default: break
            }
            at += 1
        }
        return nil
    }

    // MARK: The type

    private mutating func surface(of name: String) async -> Surface? {
        if let cached = surfaces[name] { return cached }
        let found = await makeSurface(of: name)
        surfaces[name] = found
        return found
    }

    private func makeSurface(of name: String) async -> Surface? {
        guard !Self.ambiguousNames.contains(name), !declaresGeneric(name, in: model.declarations) else { return nil }
        // Each name with the file that writes it, which decides what the name can mean.
        var queue = [(name: name, from: url, imports: model.imports)]
        var seen = Set<String>()
        var result: Surface?
        var members: [SwiftFileModel.Declaration] = []
        var decodable = false
        while let next = queue.popLast() {
            let current = next.name
            guard seen.insert(current).inserted else { continue }
            if Self.knownProtocols.contains(current) {
                if current == "Codable" || current == "Decodable" { decodable = true }
                continue
            }
            let surface = await index.surface(ofType: current)
            // One declaration of a plain kind; an alias would let an extension hide under another name.
            guard surface.types.count == 1, surface.aliases.isEmpty, let type = surface.types.first,
                  type.declaration.isTopLevel, type.declaration.generics.isEmpty,
                  [.struct, .class, .enum, .protocol].contains(type.declaration.kind),
                  await means(type, in: next.from, imports: next.imports) else { return nil }
            if current == name {
                guard type.declaration.kind != .protocol else { return nil }
                result = Surface(kind: type.declaration.kind, members: [], bodyInitializers: 0, conformsToDecodable: false)
                result?.bodyInitializers = type.declaration.members.filter { $0.kind == .initializer }.count
            }
            for part in [type] + surface.extensions {
                guard await isPlain(part) else { return nil }
                members.append(contentsOf: part.declaration.members)
                let imports = await index.model(for: part.url)?.imports ?? []
                queue.append(contentsOf: part.declaration.inherits.map { ($0, part.url, imports) })
            }
        }
        result?.members = members
        result?.conformsToDecodable = decodable
        return result
    }

    /// Whether the name of `type`, written in `file`, can only be this declaration. A type of the
    /// file's own module shadows every import. Otherwise a dependency may have one of the same name,
    /// so the file may import only Apple's modules and the type's.
    private func means(_ type: SwiftIndex.TypeRef, in file: URL, imports: [SwiftFileModel.Import]) async -> Bool {
        let home = await index.module(of: file)
        if let module = type.module {
            if module == home { return true }
            guard imports.contains(where: { $0.module == module }) else { return false }
        }
        return imports.allSatisfy { Self.systemModules.contains($0.module) || $0.module == type.module }
    }

    /// Nothing about this declaration can add members the index does not list.
    private func isPlain(_ ref: SwiftIndex.TypeRef) async -> Bool {
        func harmless(_ declaration: SwiftFileModel.Declaration) -> Bool {
            declaration.attributes.allSatisfy(Self.harmlessAttributes.contains)
        }
        guard harmless(ref.declaration), ref.declaration.members.allSatisfy(harmless),
              let source = await index.source(for: ref.url), let other = await index.model(for: ref.url),
              other.errors.isEmpty else { return false }
        // A freestanding macro in member position declares names nothing here can see.
        let utf8 = Array(source.utf8)
        guard ref.declaration.bodyBytes.upperBound <= utf8.count else { return false }
        return !String(decoding: utf8[ref.declaration.bodyBytes], as: UTF8.self)
            .split(separator: "\n")
            .contains { line in
                let line = line.drop(while: { $0 == " " || $0 == "\t" })
                // Conditions only choose among the members written, which are all listed.
                return line.hasPrefix("#") && !["#if", "#elseif", "#else", "#endif"].contains(where: line.hasPrefix)
            }
    }

    private func declaresGeneric(_ name: String, in declarations: [SwiftFileModel.Declaration]) -> Bool {
        declarations.contains { $0.generics.contains(name) || declaresGeneric(name, in: $0.members) }
    }

    // MARK: Findings

    private mutating func memberFinding(_ use: SwiftFileModel.Use, on type: String, isMetatype: Bool) async -> Finding? {
        let member = use.name
        guard let first = member.first, first.isLetter, !Self.implicitMembers.contains(member),
              let surface = await surface(of: type) else { return nil }
        // A keyword is declared between backticks and used without them.
        let named = surface.members.filter { $0.name == member || $0.name == "`\(member)`" }
        if named.isEmpty {
            guard await index.nestedTypes(in: type, visibleFrom: nil).allSatisfy({ $0.declaration.name != member }) else {
                return nil
            }
            return Finding(message: "'\(type)' has no member '\(member)'", code: "no-member")
        }
        // A method reached through the type takes the instance first, so its labels are not these.
        guard use.isCall, named.allSatisfy({ $0.kind == .function && (!isMetatype || $0.isStatic) }) else { return nil }
        return labelFinding(use, candidates: named, what: "\(type).\(member)")
    }

    private mutating func initializerFinding(_ use: SwiftFileModel.Use, type: String) async -> Finding? {
        // Without an initializer in its own braces a type has a memberwise or default one to work out,
        // which this does not do.
        guard let surface = await surface(of: type), surface.kind != .enum, surface.bodyInitializers > 0 else { return nil }
        if surface.conformsToDecodable, use.callLabels == ["from"] { return nil }
        return labelFinding(use, candidates: surface.members.filter { $0.kind == .initializer }, what: type)
    }

    private func labelFinding(
        _ use: SwiftFileModel.Use, candidates: [SwiftFileModel.Declaration], what: String
    ) -> Finding? {
        // The call must be written in full here, with no trailing closure to stand for a parameter.
        var at = use.bytes.upperBound
        guard !candidates.isEmpty, at < bytes.count, bytes[at] == UInt8(ascii: "("),
              let end = closingParenthesis(from: at), !isArgumentNameList(at...end) else { return nil }
        at = end + 1
        while at < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[at]) { at += 1 }
        if at < bytes.count, bytes[at] == UInt8(ascii: "{") { return nil }
        let labels = use.callLabels
        for candidate in candidates {
            if candidate.parameters.contains(where: \.isVariadic) || Self.accepts(candidate.parameters, labels: labels) {
                return nil
            }
        }
        let shapes = candidates.map { "(" + $0.parameters.map { "\($0.label ?? "_"):" }.joined() + ")" }
        return Finding(
            message: "'\(what)' takes \(Set(shapes).sorted().joined(separator: " or ")), not these argument labels",
            code: "argument-labels")
    }

    /// `name(from:)` names a function without calling it.
    private func isArgumentNameList(_ parentheses: ClosedRange<Int>) -> Bool {
        let inner = bytes[parentheses].dropFirst().dropLast()
        return inner.last == UInt8(ascii: ":") && !inner.contains(UInt8(ascii: " ")) && !inner.contains(UInt8(ascii: ","))
    }

    /// The labels in parameter order, leaving out only parameters that have a default.
    private static func accepts(_ parameters: [SwiftFileModel.Parameter], labels: [String]) -> Bool {
        var next = 0
        for parameter in parameters {
            if next < labels.count, labels[next] == (parameter.label ?? "_") {
                next += 1
            } else if !parameter.hasDefault {
                return false
            }
        }
        return next == labels.count
    }
}
