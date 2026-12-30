import EditorIntelligence
import Foundation

/// Decides whether completing a class name needs an `import`, and builds the edit that adds it in
/// sorted position -- or tells the caller to insert the qualified name instead when the simple
/// name is already taken by another import or a type declared in this file.
struct JavaImportInserter {
    enum Decision: Equatable {
        /// Already visible by its simple name (same package, `java.lang`, imported, or declared here).
        case none
        /// Add this import edit alongside the insertion.
        case addImport(TextEdit)
        /// The simple name would be ambiguous: insert the qualified name.
        case useQualifiedName
    }

    private let bytes: [UInt8]
    private let packageName: String
    private let imports: [(qualifiedName: String, isStatic: Bool, isOnDemand: Bool, range: Range<Int>)]
    private let declaredSimpleNames: Set<String>
    private let list: JavaImportList
    private let policy: JavaImportPolicy

    init(text: String, bytes: [UInt8], tree: JavaSyntaxTree, fileStubs: JavaSourceFileStubs, policy: JavaImportPolicy = .intellij) {
        self.bytes = bytes.isEmpty ? Array(text.utf8) : bytes
        self.packageName = fileStubs.packageName
        let list = JavaImportList(tree: tree)
        self.list = list
        self.policy = policy
        self.imports = list.entries.map {
            (qualifiedName: $0.qualifiedName, isStatic: $0.isStatic, isOnDemand: $0.isOnDemand, range: $0.range)
        }
        self.declaredSimpleNames = Set(fileStubs.classes.map(\.simpleName))
    }

    func decision(for stub: JavaClassStub) -> Decision {
        let importName = stub.qualifiedName
        let ownerPackage = stub.packageName
        // Nested types are visible when their top-level class is; keep it simple and import the
        // nested type itself (what IntelliJ does by default).
        if stub.outerQualifiedName == nil, ownerPackage == packageName || ownerPackage == "java.lang" {
            return declaredSimpleNames.contains(stub.simpleName) && ownerPackage != packageName ? .useQualifiedName : .none
        }
        if declaredSimpleNames.contains(stub.simpleName) {
            return fileDeclares(stub) ? .none : .useQualifiedName
        }
        for existing in imports where !existing.isStatic {
            if existing.isOnDemand {
                if existing.qualifiedName == (stub.outerQualifiedName ?? ownerPackage) { return .none }
            } else if existing.qualifiedName == importName {
                return .none
            } else if existing.qualifiedName.split(separator: ".").last.map(String.init) == stub.simpleName {
                return .useQualifiedName
            }
        }
        return add(qualifiedName: importName, isStatic: false)
    }

    /// Plans imports for several referenced types at once: usable (non-conflicting) types get a
    /// single combined set of import edits, and conflicting names are returned in `qualified` so
    /// the caller inserts them fully qualified. Used by generated override stubs, whose several
    /// parameter, return and throws types must all resolve together.
    func planAdding(_ stubs: [JavaClassStub]) -> (edits: [TextEdit], qualified: Set<String>) {
        var additions: [(qualifiedName: String, isStatic: Bool)] = []
        var qualified = Set<String>()
        var seen = Set<String>()
        for stub in stubs where seen.insert(stub.qualifiedName).inserted {
            switch decision(for: stub) {
            case .none:
                break
            case .useQualifiedName:
                qualified.insert(stub.qualifiedName)
            case .addImport:
                additions.append((stub.qualifiedName, false))
            }
        }
        let edits = additions.isEmpty ? [] : JavaImportOrganizer.editsAdding(additions, list: list, bytes: bytes)
        return (edits, qualified)
    }

    /// `import static owner.member`, or the qualified name when that simple name is already taken.
    func decisionForStaticMember(owner: String, member: String) -> Decision {
        let qualified = "\(owner).\(member)"
        for existing in imports where existing.isStatic {
            if existing.isOnDemand, existing.qualifiedName == owner { return .none }
            if !existing.isOnDemand, existing.qualifiedName == qualified { return .none }
            if !existing.isOnDemand, existing.qualifiedName.hasSuffix(".\(member)") { return .useQualifiedName }
        }
        if declaredSimpleNames.contains(member) { return .useQualifiedName }
        for existing in imports where !existing.isStatic && !existing.isOnDemand {
            if existing.qualifiedName.split(separator: ".").last.map(String.init) == member {
                return .useQualifiedName
            }
        }
        return add(qualifiedName: qualified, isStatic: true)
    }

    private func fileDeclares(_ stub: JavaClassStub) -> Bool {
        stub.packageName == packageName && declaredSimpleNames.contains(stub.simpleName)
    }

    private func add(qualifiedName: String, isStatic: Bool) -> Decision {
        let edits = JavaImportOrganizer.editsAdding([(qualifiedName, isStatic)], list: list, bytes: bytes)
        guard let edit = edits.first else { return .none }
        return .addImport(edit)
    }

    /// Line, UTF-16 column and UTF-16 offset for a UTF-8 byte offset.
    static func textPosition(forByteOffset byteOffset: Int, in bytes: [UInt8]) -> TextPosition {
        let found = bytes.withUnsafeBufferPointer { JavaUTF8Offsets.position(ofByte: byteOffset, in: $0) }
        return TextPosition(line: found.line, column: found.column, utf16Offset: found.utf16Offset)
    }
}
