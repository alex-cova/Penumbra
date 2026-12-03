import Foundation

/// One resolved reference stored for a file: which symbol an identifier at `byteStart` means, and how.
struct JavaStoredReference: Hashable, Sendable {
    /// ``JavaSymbolKey`` text: the symbol it resolved to, or a name-only marker for a member access whose receiver
    /// could not be typed.
    let symbol: String
    /// UTF-8 range of the identifier in the file's text.
    let byteStart: Int
    let byteLength: Int
    let kind: JavaUsage.Kind
    let confidence: JavaUsage.Confidence

    var byteRange: Range<Int> { byteStart..<(byteStart + byteLength) }
}

/// What a file's identifiers resolve to, resolved once, plus the facts that say when the answer can go stale.
struct JavaFileReferences: Sendable, Equatable {
    var references: [JavaStoredReference]
    /// Each simple name the file declares (a type, a field or a method), with a hash of everything it declares under
    /// that name. When the file's surface changes, only the names whose hash moved, appeared or disappeared can make
    /// another file that mentions them resolve differently; a name that kept its declarations did not.
    var declarations: [String: UInt64]
    var declaredNames: Set<String> { Set(declarations.keys) }

    /// Hash of everything another file can see: each type's kind, modifiers, supertypes and every member's signature.
    /// Unchanged means the edit was inside bodies, and no other file's answers moved.
    var surfaceHash: UInt64
    /// Hash of the supertype lists alone. A change moves what every member name means below a type, which a name
    /// diff cannot bound, so it makes the whole root's stored answers stale.
    var hierarchyHash: UInt64
    /// Each type's supertypes, `"qualified.Name\u{1F}Super1,Super2"`. A type that exists before and after with other
    /// supertypes moves what every member name means below it; a type that appears or disappears does not (nothing could
    /// reach it without mentioning its name).
    var hierarchy: [String] = []
    /// Hash of the text these answers were resolved from. A search that is handed an editor's text for the file uses the
    /// stored answers only if it hashes the same, so unsaved edits can never be answered with the saved text's results.
    var contentHash: UInt64 = 0
    /// Byte ranges whose answers are not stored because the text there did not parse (see ``JavaTolerantSource``), merged
    /// and sorted. Empty for a file that parsed cleanly. A search reads the stored answers outside these ranges and
    /// resolves the file on demand inside them.
    var damaged: [Range<Int>] = []
    var isDamaged: Bool { !damaged.isEmpty }
    func isDamaged(_ range: Range<Int>) -> Bool {
        damaged.contains { $0.lowerBound < range.upperBound && range.lowerBound < $0.upperBound }
    }
}

/// A fast, non-cryptographic hash of a file's text (FNV-1a over its UTF-8), to tell whether two texts differ.
enum JavaContentHash {
    static func of(_ bytes: [UInt8]) -> UInt64 {
        var value: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in bytes {
            value ^= UInt64(byte)
            value = value &* 0x0000_0100_0000_01B3
        }
        return value
    }

    static func of(_ text: String) -> UInt64 {
        var value: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            value ^= UInt64(byte)
            value = value &* 0x0000_0100_0000_01B3
        }
        return value
    }
}

/// The text a symbol is stored under. Locals have none: they resolve inside one file without the index.
enum JavaSymbolKey {
    private static let separator = "\u{1F}"

    static func key(for id: JavaSymbolID) -> String? {
        switch id {
        case .type(let name): return "T|\(name)"
        case .method(let owner, let name, let keys): return "M|\(owner)|\(name)|\(keys.joined(separator: separator))"
        case .constructor(let owner, let keys): return "C|\(owner)|\(keys.joined(separator: separator))"
        case .field(let owner, let name): return "F|\(owner)|\(name)"
        case .local, .localType: return nil
        }
    }

    /// A call whose receiver could not be typed: it may be a call of any method with this name.
    static func ambiguousMethod(_ name: String) -> String { "?M|\(name)" }
    /// A field access whose receiver could not be typed.
    static func ambiguousField(_ name: String) -> String { "?F|\(name)" }

    /// The name-only marker a search for `id` also has to look at, if any.
    static func ambiguousKey(for id: JavaSymbolID) -> String? {
        switch id {
        case .method(_, let name, _): return ambiguousMethod(name)
        case .field(_, let name): return ambiguousField(name)
        default: return nil
        }
    }
}

extension JavaFileReferences {
    /// The names whose declarations differ between `old` and this version (or all of this version's names for a new
    /// file): the ones another file may now resolve differently.
    func changedNames(from old: JavaFileReferences?) -> Set<String> {
        guard let old else { return declaredNames }
        var changed = Set<String>()
        for (name, hash) in declarations where old.declarations[name] != hash { changed.insert(name) }
        for name in old.declarations.keys where declarations[name] == nil { changed.insert(name) }
        return changed
    }

    /// Whether a type this file declared before (`old`) now has other supertypes.
    func hierarchyMoved(from old: JavaFileReferences) -> Bool {
        func table(_ entries: [String]) -> [String: String] {
            var result: [String: String] = [:]
            for entry in entries {
                let parts = entry.split(separator: "\u{1F}", maxSplits: 1, omittingEmptySubsequences: false)
                if let name = parts.first { result[String(name)] = parts.count > 1 ? String(parts[1]) : "" }
            }
            return result
        }
        let before = table(old.hierarchy)
        let now = table(hierarchy)
        return before.contains { name, supers in now[name].map { $0 != supers } ?? false }
    }

    /// The usages of `id` in the file, as a search of the same file would report them: what resolved to `id` exactly,
    /// then, for a method or field, the accesses whose receiver could not be typed and whose name matches (an
    /// identifier that resolved to `id` is not listed twice).
    func usages(of id: JavaSymbolID, locator: JavaUsageLocator) -> [JavaUsage] {
        guard let key = JavaSymbolKey.key(for: id) else { return [] }
        var found: [Range<Int>: JavaStoredReference] = [:]
        for reference in references where reference.symbol == key && found[reference.byteRange] == nil {
            found[reference.byteRange] = reference
        }
        if let ambiguous = JavaSymbolKey.ambiguousKey(for: id) {
            for reference in references where reference.symbol == ambiguous && found[reference.byteRange] == nil {
                found[reference.byteRange] = reference
            }
        }
        return found.values.sorted { $0.byteStart < $1.byteStart }.map {
            locator.usage(byteRange: $0.byteRange, kind: $0.kind, confidence: $0.confidence)
        }
    }

    /// Whether any reference in the file can be a usage of `id` (for choosing files without decoding positions).
    func mentions(_ id: JavaSymbolID) -> Bool {
        guard let key = JavaSymbolKey.key(for: id) else { return false }
        let ambiguous = JavaSymbolKey.ambiguousKey(for: id)
        return references.contains { $0.symbol == key || $0.symbol == ambiguous }
    }
}

/// The declaration surface of a file, from its stubs.
enum JavaDeclarationSurface {
    struct Result {
        var declarations: [String: UInt64]
        var surfaceHash: UInt64
        var hierarchyHash: UInt64
        var hierarchy: [String]
    }

    static func of(_ file: JavaSourceFileStubs) -> Result {
        var declarations: [String: UInt64] = [:]
        /// Order-independent: each declaration's hash is folded into its name's with XOR.
        func declare(_ name: String, _ signature: String) {
            var hash = FNV()
            hash.add(signature)
            declarations[name, default: 0] ^= hash.value
        }
        var surface = FNV()
        var hierarchy = FNV()
        var hierarchyEntries: [String] = []
        for stub in file.classes.sorted(by: { $0.qualifiedName < $1.qualifiedName }) {
            let supertypes = ([stub.superclass].compactMap { $0 } + stub.interfaces).map(JavaSignatureText.text(of:)).joined(separator: ",")
            let header = "C|\(stub.qualifiedName)|\(stub.kind)|\(stub.modifiers.rawValue)|\(supertypes)"
            hierarchy.add("\(stub.qualifiedName)|\(stub.kind)|\(supertypes)")
            hierarchyEntries.append("\(stub.qualifiedName)\u{1F}\(supertypes)")
            surface.add(header + "|" + stub.typeParameters.map(\.name).joined(separator: ","))
            declare(stub.simpleName, header + "|" + stub.typeParameters.map(\.name).joined(separator: ","))
            for field in stub.fields.sorted(by: { $0.name < $1.name }) {
                let signature = "F|\(field.name)|\(JavaSignatureText.text(of: field.type))|\(field.modifiers.rawValue)"
                surface.add(signature)
                declare(field.name, signature)
            }
            let methods = stub.methods.map { method -> String in
                let parameters = method.parameters.map { JavaSignatureText.text(of: $0.type) }.joined(separator: ",")
                let thrown = method.thrownTypes.map(JavaSignatureText.text(of:)).joined(separator: ",")
                let typeParameters = method.typeParameters.map(\.name).joined(separator: ",")
                let signature = "M|\(method.isConstructor ? "<init>" : method.name)|\(parameters)|\(JavaSignatureText.text(of: method.returnType))|\(method.modifiers.rawValue)|\(thrown)|\(typeParameters)"
                if !method.isConstructor { declare(method.name, signature) }
                return signature
            }
            for method in methods.sorted() { surface.add(method) }
        }
        return Result(declarations: declarations, surfaceHash: surface.value, hierarchyHash: hierarchy.value, hierarchy: hierarchyEntries)
    }

    /// FNV-1a over the UTF-8 of each added line. Not cryptographic: it only has to tell two surfaces apart.
    private struct FNV {
        private(set) var value: UInt64 = 0xcbf2_9ce4_8422_2325

        mutating func add(_ text: String) {
            for byte in text.utf8 {
                value ^= UInt64(byte)
                value = value &* 0x0000_0100_0000_01B3
            }
            value ^= 0x0A
            value = value &* 0x0000_0100_0000_01B3
        }
    }
}
