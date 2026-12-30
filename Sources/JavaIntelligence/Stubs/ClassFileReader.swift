import Foundation

public enum ClassFileError: Error, Sendable {
    case badMagic
    case truncated
    case unsupportedConstantTag(UInt8)
    case badConstantPoolIndex(Int)
}

/// Controls how much of a class file `ClassFileReader` decodes. Library roots (JDK, JARs) only
/// need public API, so private/synthetic/bridge members are dropped and `Code` is never read.
public struct ClassFileReadOptions: Sendable {
    /// Drop private, synthetic and bridge members (used for library roots; kept for source-derived
    /// stubs isn't relevant since those come from ``JavaSourceStubBuilder`` instead).
    public var membersPublicAPIOnly: Bool
    public init(membersPublicAPIOnly: Bool = true) {
        self.membersPublicAPIOnly = membersPublicAPIOnly
    }
}

/// Decodes a JVM `.class` file (JVMS §4) into a ``JavaClassStub``, reading only the structural
/// data needed for completion: the constant pool, access flags, superclass/interfaces, and
/// field/method headers with their `Signature`, `Exceptions`, `MethodParameters`, `Deprecated`
/// and `RuntimeVisibleAnnotations` attributes. `Code` attributes (actual bytecode) are skipped
/// entirely — this is a stub reader, not a decompiler.
public enum ClassFileReader {
    public static func read(_ bytes: Data, origin: JavaStubOrigin, options: ClassFileReadOptions = ClassFileReadOptions()) throws -> JavaClassStub {
        try readDetailed(bytes, origin: origin, options: options).stub
    }

    /// `read`, and the nullness default the class's own annotations set (`@NullMarked`, `@NonNullApi`...), nil when it has none.
    /// A `package-info.class` read this way gives the default of its package.
    static func readDetailed(
        _ bytes: Data, origin: JavaStubOrigin, options: ClassFileReadOptions = ClassFileReadOptions()
    ) throws -> (stub: JavaClassStub, marking: JavaNullnessDefault?) {
        var cursor = BinaryCursor(bytes)
        let magic = try cursor.readUInt32()
        guard magic == 0xCAFE_BABE else { throw ClassFileError.badMagic }
        _ = try cursor.readUInt16() // minor version
        _ = try cursor.readUInt16() // major version

        let pool = try ConstantPool(reading: &cursor)

        let accessFlags = try cursor.readUInt16()
        let thisClassIndex = try cursor.readUInt16()
        let superClassIndex = try cursor.readUInt16()

        let binaryName = try pool.className(at: thisClassIndex)
        let superBinaryName = superClassIndex == 0 ? nil : try? pool.className(at: superClassIndex)

        let interfaceCount = try cursor.readUInt16()
        var interfaceNames: [String] = []
        interfaceNames.reserveCapacity(Int(interfaceCount))
        for _ in 0..<interfaceCount {
            let idx = try cursor.readUInt16()
            interfaceNames.append(try pool.className(at: idx))
        }

        let fieldCount = try cursor.readUInt16()
        var fields: [JavaFieldStub] = []
        for _ in 0..<fieldCount {
            if let field = try readMember(&cursor, pool: pool, isMethod: false, options: options), case .field(let f) = field.kind {
                fields.append(f)
            }
        }

        let methodCount = try cursor.readUInt16()
        var methods: [JavaMethodStub] = []
        for _ in 0..<methodCount {
            if let method = try readMember(&cursor, pool: pool, isMethod: true, options: options), case .method(let m) = method.kind {
                methods.append((accessFlags & 0x0200) != 0 ? Self.markingDefault(m) : m)
            }
        }

        // Class attributes: Signature, InnerClasses, Deprecated, RuntimeVisibleAnnotations, Record.
        var classSignature: String?
        var isDeprecated = false
        var innerTypeNames: [String] = []
        var isRecord = false
        var markingNames: [String] = []
        let hasEnumSuper = superBinaryName == "java/lang/Enum" || superBinaryName == "java.lang.Enum"

        let attrCount = try cursor.readUInt16()
        for _ in 0..<attrCount {
            let nameIndex = try cursor.readUInt16()
            let length = try cursor.readUInt32()
            let attrName = (try? pool.utf8(at: nameIndex)) ?? ""
            let attrStart = cursor.offset
            switch attrName {
            case "Signature":
                let idx = try cursor.readUInt16()
                classSignature = try? pool.utf8(at: idx)
            case "Deprecated":
                isDeprecated = true
            case "InnerClasses":
                let count = try cursor.readUInt16()
                for _ in 0..<count {
                    let innerIdx = try cursor.readUInt16()
                    let outerIdx = try cursor.readUInt16()
                    let nameIdx = try cursor.readUInt16()
                    _ = try cursor.readUInt16() // inner_class_access_flags
                    // Only direct, named members of *this* class (outer == this, name != 0 => not anonymous).
                    if outerIdx != 0, nameIdx != 0, outerIdx == thisClassIndex,
                       let innerBinary = try? pool.className(at: innerIdx) {
                        innerTypeNames.append(JavaTypeRef.qualifiedName(fromInternalName: innerBinary))
                    }
                }
            case "RuntimeVisibleAnnotations", "RuntimeInvisibleAnnotations":
                if let count = try? cursor.readUInt16() {
                    for _ in 0..<count {
                        guard let name = try? readAnnotation(&cursor, pool: pool) else { break }
                        markingNames.append(name)
                    }
                }
            case "Record":
                isRecord = true
                // RecordComponent entries are skipped structurally; record accessors are already
                // emitted as normal public methods by javac, so no extra decoding is needed here.
                cursor.offset = attrStart + Int(length)
            default:
                break
            }
            cursor.offset = attrStart + Int(length)
        }

        let isInterface = (accessFlags & 0x0200) != 0
        let isAnnotation = (accessFlags & 0x2000) != 0
        let isEnum = (accessFlags & 0x4000) != 0 || hasEnumSuper
        let kind: JavaTypeKind = isAnnotation ? .annotationKind
            : isRecord ? .recordKind
            : isEnum ? .enumKind
            : isInterface ? .interfaceKind
            : .classKind

        let qualifiedBinary = binaryName.replacingOccurrences(of: "/", with: ".")
        let (qualifiedName, packageName, simpleName, outerQualifiedName) = Self.splitName(qualifiedBinary)

        var modifiers = JavaModifiers.fromClassAccessFlags(accessFlags)
        if isDeprecated { modifiers.insert(.deprecatedFlag) }

        var typeParameters: [JavaTypeParameter] = []
        var superclass: JavaTypeRef? = superBinaryName.map { .classType(qualifiedName: JavaTypeRef.qualifiedName(fromInternalName: $0), arguments: [], outer: nil) }
        var interfaces: [JavaTypeRef] = interfaceNames.map { .classType(qualifiedName: JavaTypeRef.qualifiedName(fromInternalName: $0), arguments: [], outer: nil) }

        if let sig = classSignature, let parsed = GenericSignatureParser.parseClassSignature(sig) {
            typeParameters = parsed.typeParameters
            superclass = parsed.superclass
            interfaces = parsed.interfaces
        }

        let stub = JavaClassStub(
            binaryName: qualifiedBinary,
            qualifiedName: qualifiedName,
            simpleName: simpleName,
            packageName: packageName,
            outerQualifiedName: outerQualifiedName,
            kind: kind,
            modifiers: modifiers,
            typeParameters: typeParameters,
            superclass: kind == .interfaceKind ? nil : superclass,
            interfaces: interfaces,
            fields: fields,
            methods: methods,
            innerTypeNames: innerTypeNames,
            origin: origin
        )
        return (stub, JavaNullnessDefault.combining(markingNames))
    }

    /// Splits a binary name (package separated by '.', nested types separated by '$', both already
    /// converted from the class file's '/'-for-package form) into its parts. E.g.
    /// "java.util.Map$Entry" -> qualifiedName "java.util.Map.Entry", package "java.util",
    /// simpleName "Entry", outer "java.util.Map".
    private static func splitName(_ qualifiedBinary: String) -> (qualifiedName: String, packageName: String, simpleName: String, outerQualifiedName: String?) {
        let nestedParts = qualifiedBinary.components(separatedBy: "$")
        let topLevel = nestedParts[0]
        let packageName: String
        let topSimpleName: String
        if let lastDot = topLevel.range(of: ".", options: .backwards) {
            packageName = String(topLevel[..<lastDot.lowerBound])
            topSimpleName = String(topLevel[topLevel.index(after: lastDot.lowerBound)...])
        } else {
            packageName = ""
            topSimpleName = topLevel
        }
        let simpleChain = [topSimpleName] + nestedParts.dropFirst()
        let simpleName = simpleChain.last ?? topSimpleName
        let qualifiedName = packageName.isEmpty ? simpleChain.joined(separator: ".") : "\(packageName).\(simpleChain.joined(separator: "."))"
        let outerQualifiedName: String?
        if simpleChain.count > 1 {
            let outerChain = simpleChain.dropLast()
            outerQualifiedName = packageName.isEmpty ? outerChain.joined(separator: ".") : "\(packageName).\(outerChain.joined(separator: "."))"
        } else {
            outerQualifiedName = nil
        }
        return (qualifiedName, packageName, simpleName, outerQualifiedName)
    }

    // MARK: - Members

    /// Class files mark no method `default`: an interface method with a body is one that is neither abstract, static
    /// nor private (JVMS 4.6).
    private static func markingDefault(_ method: JavaMethodStub) -> JavaMethodStub {
        let flags = method.modifiers
        let excluded: JavaModifiers = [.abstractFlag, .staticFlag, .privateFlag, .synthetic, .bridge]
        guard !method.isConstructor, flags.isDisjoint(with: excluded) else {
            return method
        }
        return JavaMethodStub(
            name: method.name, typeParameters: method.typeParameters, parameters: method.parameters,
            returnType: method.returnType, thrownTypes: method.thrownTypes, modifiers: flags.union(.defaultMethod),
            isConstructor: false, javadoc: method.javadoc, returnNullness: method.returnNullness, contract: method.contract
        )
    }

    private enum MemberKind {
        case field(JavaFieldStub)
        case method(JavaMethodStub)
    }
    private struct MemberResult { let kind: MemberKind }

    // MARK: - Annotations

    private static func isArray(_ type: JavaTypeRef) -> Bool {
        if case .array = type { return true }
        return false
    }

    /// The one thing the annotations on a member promise about its value, or nil when they promise nothing or disagree.
    private static func promise(declaration: Set<JavaDeclaredNullness>, type: Set<JavaDeclaredNullness>, of memberType: JavaTypeRef) -> JavaDeclaredNullness? {
        guard isReference(memberType) else { return nil }
        let promises = type.union(isArray(memberType) ? [] : declaration)
        return promises.count == 1 ? promises.first : nil
    }

    private static func isReference(_ type: JavaTypeRef) -> Bool {
        switch type {
        case .void, .primitive: return false
        default: return true
        }
    }

    /// An annotation attribute this reader does not understand; the method then simply has no nullness.
    private struct AnnotationFormatError: Error {}

    /// The nullness promised by the annotations in a `Runtime(In)VisibleAnnotations` attribute.
    private static func declarationNullness(
        _ cursor: inout BinaryCursor, pool: ConstantPool, contract: inout String?
    ) throws -> Set<JavaDeclaredNullness> {
        var found = Set<JavaDeclaredNullness>()
        let count = try cursor.readUInt16()
        for _ in 0..<count {
            if let name = try readAnnotation(&cursor, pool: pool, contract: &contract), let promise = JavaDeclaredNullness.forAnnotation(named: name) {
                found.insert(promise)
            }
        }
        return found
    }

    /// What a `Runtime(In)VisibleParameterAnnotations` attribute promises for each parameter it lists.
    private static func parameterNullness(_ cursor: inout BinaryCursor, pool: ConstantPool) throws -> [Set<JavaDeclaredNullness>] {
        let parameters = try cursor.readUInt8()
        var table: [Set<JavaDeclaredNullness>] = []
        for _ in 0..<parameters {
            var promises = Set<JavaDeclaredNullness>()
            let count = try cursor.readUInt16()
            for _ in 0..<count {
                if let name = try readAnnotation(&cursor, pool: pool), let promise = JavaDeclaredNullness.forAnnotation(named: name) {
                    promises.insert(promise)
                }
            }
            table.append(promises)
        }
        return table
    }

    /// The nullness promised by type annotations that sit on the member's own type with an empty type path: the return type
    /// of a method (target type 0x14) or a field's type (0x13), and a parameter's type (0x16, by index). A path leads into
    /// an array or a type argument, which is about the elements or the argument, not the value (JVMS 4.7.20).
    private static func typeAnnotationNullness(
        _ cursor: inout BinaryCursor, pool: ConstantPool, resultTarget: UInt8
    ) throws -> (result: Set<JavaDeclaredNullness>, parameters: [Int: Set<JavaDeclaredNullness>]) {
        var result = Set<JavaDeclaredNullness>()
        var parameters: [Int: Set<JavaDeclaredNullness>] = [:]
        let count = try cursor.readUInt16()
        for _ in 0..<count {
            let target = try cursor.readUInt8()
            var parameterIndex: Int?
            // target_info, by target_type. Only the targets a method or a field can carry exist in their attribute.
            switch target {
            case 0x01: _ = try cursor.readUInt8()
            case 0x16: parameterIndex = Int(try cursor.readUInt8())
            case 0x12: _ = try cursor.readUInt8(); _ = try cursor.readUInt8()
            case 0x13, 0x14, 0x15: break
            case 0x17: _ = try cursor.readUInt16()
            default: throw AnnotationFormatError()
            }
            let pathLength = try cursor.readUInt8()
            for _ in 0..<pathLength { _ = try cursor.readUInt8(); _ = try cursor.readUInt8() }
            let name = try readAnnotation(&cursor, pool: pool)
            guard pathLength == 0, let name, let promise = JavaDeclaredNullness.forAnnotation(named: name) else { continue }
            if target == resultTarget { result.insert(promise) }
            if target == 0x16, let parameterIndex { parameters[parameterIndex, default: []].insert(promise) }
        }
        return (result, parameters)
    }

    /// Reads one `annotation` structure (JVMS 4.7.16) and returns the simple name of its type, skipping its elements.
    private static func readAnnotation(_ cursor: inout BinaryCursor, pool: ConstantPool) throws -> String? {
        var ignored: String?
        return try readAnnotation(&cursor, pool: pool, contract: &ignored)
    }

    /// As above, and when the annotation is a `Contract` (JetBrains, any package) its `value` string goes to `contract`.
    private static func readAnnotation(_ cursor: inout BinaryCursor, pool: ConstantPool, contract: inout String?) throws -> String? {
        let typeIndex = try cursor.readUInt16()
        let descriptor = (try? pool.utf8(at: typeIndex)) ?? ""
        let isContract = descriptor.hasSuffix("/Contract;") || descriptor == "LContract;"
        let pairs = try cursor.readUInt16()
        for _ in 0..<pairs {
            let elementName = (try? pool.utf8(at: try cursor.readUInt16())) ?? ""
            if isContract, elementName == "value", cursor.offset < cursor.data.count, cursor.data[cursor.offset] == UInt8(ascii: "s") {
                _ = try cursor.readUInt8()
                contract = try? pool.utf8(at: try cursor.readUInt16())
            } else {
                try skipElementValue(&cursor, pool: pool)
            }
        }
        // `Lorg/jetbrains/annotations/Nullable;` and a nested `Lp/Outer$Nullable;` both end in the simple name.
        guard descriptor.hasPrefix("L"), descriptor.hasSuffix(";") else { return nil }
        let internalName = descriptor.dropFirst().dropLast()
        let afterPackage = internalName.split(separator: "/").last ?? internalName
        return String(afterPackage.split(separator: "$").last ?? afterPackage)
    }

    private static func skipElementValue(_ cursor: inout BinaryCursor, pool: ConstantPool) throws {
        let tag = try cursor.readUInt8()
        switch UnicodeScalar(tag) {
        case "B", "C", "D", "F", "I", "J", "S", "Z", "s", "c":
            _ = try cursor.readUInt16()
        case "e":
            _ = try cursor.readUInt16()
            _ = try cursor.readUInt16()
        case "@":
            _ = try readAnnotation(&cursor, pool: pool)
        case "[":
            let count = try cursor.readUInt16()
            for _ in 0..<count { try skipElementValue(&cursor, pool: pool) }
        default:
            throw AnnotationFormatError()
        }
    }

    private static func readMember(_ cursor: inout BinaryCursor, pool: ConstantPool, isMethod: Bool, options: ClassFileReadOptions) throws -> MemberResult? {
        let accessFlags = try cursor.readUInt16()
        let nameIndex = try cursor.readUInt16()
        let descriptorIndex = try cursor.readUInt16()
        let name = (try? pool.utf8(at: nameIndex)) ?? "?"
        let descriptor = (try? pool.utf8(at: descriptorIndex)) ?? ""

        var signature: String?
        var isDeprecated = false
        var parameterNames: [String?]?
        /// What a declaration annotation (`@Nullable String f()`) and a type annotation on the member's own type promise. A
        /// declaration annotation on an array type is ambiguous (the older convention means the array, JSpecify the elements),
        /// so it counts for nothing there, as it does when read from source; `String @Nullable []` is unambiguous.
        var declarationPromises = Set<JavaDeclaredNullness>()
        var typePromises = Set<JavaDeclaredNullness>()
        /// What annotations promise for each parameter: a declaration table (one entry per parameter) and type annotations by index.
        var parameterTable: [Set<JavaDeclaredNullness>]?
        var typeAnnotatedParameters: [Int: Set<JavaDeclaredNullness>] = [:]
        var contract: String?

        let attrCount = try cursor.readUInt16()
        for _ in 0..<attrCount {
            let attrNameIndex = try cursor.readUInt16()
            let length = try cursor.readUInt32()
            let attrName = (try? pool.utf8(at: attrNameIndex)) ?? ""
            let attrStart = cursor.offset
            switch attrName {
            case "Signature":
                let idx = try cursor.readUInt16()
                signature = try? pool.utf8(at: idx)
            case "Deprecated":
                isDeprecated = true
            case "RuntimeVisibleAnnotations", "RuntimeInvisibleAnnotations":
                // JetBrains' annotations have CLASS retention (invisible); Spring's and `javax`'s are RUNTIME.
                if let found = try? Self.declarationNullness(&cursor, pool: pool, contract: &contract) { declarationPromises.formUnion(found) }
            case "RuntimeVisibleParameterAnnotations", "RuntimeInvisibleParameterAnnotations":
                if isMethod, let table = try? Self.parameterNullness(&cursor, pool: pool) {
                    // The visible and the invisible table cover the same parameters: merge them entry by entry.
                    if let existing = parameterTable, existing.count == table.count {
                        parameterTable = zip(existing, table).map { $0.union($1) }
                    } else if parameterTable == nil {
                        parameterTable = table
                    }
                }
            case "RuntimeVisibleTypeAnnotations", "RuntimeInvisibleTypeAnnotations":
                // JSpecify's `@Nullable` is a type annotation: on a return type, a field's type or a parameter's type it is
                // recorded here, with an empty type path (a path into `[]` or `<>` is about the elements or an argument).
                if let found = try? Self.typeAnnotationNullness(&cursor, pool: pool, resultTarget: isMethod ? 0x14 : 0x13) {
                    typePromises.formUnion(found.result)
                    for (index, promises) in found.parameters { typeAnnotatedParameters[index, default: []].formUnion(promises) }
                }
            case "MethodParameters":
                let count = try cursor.readUInt8()
                var names: [String?] = []
                for _ in 0..<count {
                    let nIdx = try cursor.readUInt16()
                    _ = try cursor.readUInt16() // access_flags
                    names.append(nIdx == 0 ? nil : try? pool.utf8(at: nIdx))
                }
                parameterNames = names
            default:
                break
            }
            cursor.offset = attrStart + Int(length)
        }

        let modifiers = isMethod
            ? JavaModifiers.fromMethodAccessFlags(accessFlags)
            : JavaModifiers.fromFieldAccessFlags(accessFlags)
        var finalModifiers = modifiers
        if isDeprecated { finalModifiers.insert(.deprecatedFlag) }

        if options.membersPublicAPIOnly {
            if finalModifiers.contains(.synthetic) || finalModifiers.contains(.bridge) { return nil }
            if finalModifiers.contains(.privateFlag) || finalModifiers.isPackagePrivate { return nil }
            if name == "<clinit>" { return nil }
        }

        if isMethod {
            let isConstructor = name == "<init>"
            var params: [JavaParameterStub]
            var returnType: JavaTypeRef
            var typeParams: [JavaTypeParameter] = []
            var thrown: [JavaTypeRef] = []

            if let sig = signature, let parsed = GenericSignatureParser.parseMethodSignature(sig) {
                typeParams = parsed.typeParameters
                returnType = parsed.returnType
                thrown = parsed.thrownTypes
                params = zip(parsed.parameters, 0..<parsed.parameters.count).map { type, i in
                    JavaParameterStub(name: parameterNames?[safe: i] ?? nil, type: type)
                }
            } else if let decoded = DescriptorParser.parseMethodDescriptor(descriptor) {
                returnType = decoded.returnType
                params = zip(decoded.parameters, 0..<decoded.parameters.count).map { type, i in
                    JavaParameterStub(name: parameterNames?[safe: i] ?? nil, type: type)
                }
            } else {
                return nil
            }

            // Parameter nullness. A constructor of an inner class or an enum has synthetic leading parameters that an annotation
            // table may or may not count, so a table is trusted only when it has one entry per descriptor parameter, and a
            // constructor's type annotations (indexed by explicit parameter) are not read at all.
            func promise(_ set: Set<JavaDeclaredNullness>) -> JavaDeclaredNullness? { set.count == 1 ? set.first : nil }
            let tableFits = parameterTable.map { $0.count == params.count } ?? false
            params = params.enumerated().map { index, parameter in
                guard Self.isReference(parameter.type) else { return parameter }
                var promises = Set<JavaDeclaredNullness>()
                if tableFits, let table = parameterTable, !Self.isArray(parameter.type) { promises.formUnion(table[index]) }
                if !isConstructor, let typed = typeAnnotatedParameters[index] { promises.formUnion(typed) }
                return JavaParameterStub(name: parameter.name, type: parameter.type, nullness: promise(promises))
            }

            let displayName = isConstructor ? "<init>" : name
            return MemberResult(kind: .method(JavaMethodStub(
                name: displayName,
                typeParameters: typeParams,
                parameters: params,
                returnType: returnType,
                thrownTypes: thrown,
                modifiers: finalModifiers,
                isConstructor: isConstructor,
                // Both promises at once promise nothing.
                returnNullness: Self.promise(declaration: declarationPromises, type: typePromises, of: returnType),
                contract: isConstructor ? nil : contract
            )))
        } else {
            let type: JavaTypeRef
            if let sig = signature {
                type = fieldSignatureType(sig) ?? DescriptorParser.parseFieldDescriptor(descriptor) ?? .classType(qualifiedName: "java.lang.Object", arguments: [], outer: nil)
            } else {
                type = DescriptorParser.parseFieldDescriptor(descriptor) ?? .classType(qualifiedName: "java.lang.Object", arguments: [], outer: nil)
            }
            return MemberResult(kind: .field(JavaFieldStub(
                name: name, type: type, modifiers: finalModifiers,
                nullness: Self.promise(declaration: declarationPromises, type: typePromises, of: type))))
        }
    }

    /// Field `Signature` attributes hold a bare `FieldTypeSignature` (no method wrapper), which
    /// `GenericSignatureParser`'s public entry points don't parse directly, so this small local
    /// helper reuses `parseMethodSignature`'s inner grammar by wrapping it as a synthetic 1-param
    /// method signature and pulling the parameter back out.
    private static func fieldSignatureType(_ text: String) -> JavaTypeRef? {
        guard let parsed = GenericSignatureParser.parseMethodSignature("(\(text))V") else { return nil }
        return parsed.parameters.first
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

extension JavaModifiers {
    static func fromClassAccessFlags(_ flags: UInt16) -> JavaModifiers {
        var m: JavaModifiers = []
        if flags & 0x0001 != 0 { m.insert(.publicFlag) }
        if flags & 0x0010 != 0 { m.insert(.finalFlag) }
        if flags & 0x0400 != 0 { m.insert(.abstractFlag) }
        if flags & 0x1000 != 0 { m.insert(.synthetic) }
        return m
    }

    static func fromFieldAccessFlags(_ flags: UInt16) -> JavaModifiers {
        var m: JavaModifiers = []
        if flags & 0x0001 != 0 { m.insert(.publicFlag) }
        if flags & 0x0002 != 0 { m.insert(.privateFlag) }
        if flags & 0x0004 != 0 { m.insert(.protectedFlag) }
        if flags & 0x0008 != 0 { m.insert(.staticFlag) }
        if flags & 0x0010 != 0 { m.insert(.finalFlag) }
        if flags & 0x1000 != 0 { m.insert(.synthetic) }
        if flags & 0x4000 != 0 { m.insert(.enumConstant) }
        return m
    }

    static func fromMethodAccessFlags(_ flags: UInt16) -> JavaModifiers {
        var m: JavaModifiers = []
        if flags & 0x0001 != 0 { m.insert(.publicFlag) }
        if flags & 0x0002 != 0 { m.insert(.privateFlag) }
        if flags & 0x0004 != 0 { m.insert(.protectedFlag) }
        if flags & 0x0008 != 0 { m.insert(.staticFlag) }
        if flags & 0x0010 != 0 { m.insert(.finalFlag) }
        if flags & 0x0400 != 0 { m.insert(.abstractFlag) }
        if flags & 0x0080 != 0 { m.insert(.varargs) }
        if flags & 0x1000 != 0 { m.insert(.synthetic) }
        if flags & 0x0040 != 0 { m.insert(.bridge) }
        return m
    }
}

/// The parts of a compiled `module-info.class` that module imports need.
public struct ClassModuleInfo: Sendable, Equatable {
    public let name: String
    public let requiresTransitive: [String]
    public let exports: Set<String>

    public init(name: String, requiresTransitive: [String], exports: Set<String>) {
        self.name = name
        self.requiresTransitive = requiresTransitive
        self.exports = exports
    }
}

extension ClassFileReader {
    /// Reads a compiled `module-info.class`: module name, `requires transitive` names and the
    /// unqualified exports (qualified `exports … to …` are left out), dotted. `nil` when the bytes
    /// carry no `Module` attribute.
    public static func moduleInfo(ofModuleInfo bytes: Data) throws -> ClassModuleInfo? {
        var cursor = BinaryCursor(bytes)
        guard try cursor.readUInt32() == 0xCAFE_BABE else { throw ClassFileError.badMagic }
        _ = try cursor.readUInt16()
        _ = try cursor.readUInt16()
        let pool = try ConstantPool(reading: &cursor)
        _ = try cursor.readUInt16() // access flags
        _ = try cursor.readUInt16() // this_class
        _ = try cursor.readUInt16() // super_class
        guard try cursor.readUInt16() == 0, try cursor.readUInt16() == 0, try cursor.readUInt16() == 0 else { return nil }
        let attributeCount = try cursor.readUInt16()
        for _ in 0..<attributeCount {
            let name = (try? pool.utf8(at: try cursor.readUInt16())) ?? ""
            let length = Int(try cursor.readUInt32())
            let end = cursor.offset + length
            defer { cursor.offset = end }
            guard name == "Module" else { continue }
            let moduleName = try pool.moduleName(at: try cursor.readUInt16())
            _ = try cursor.readUInt16() // module_flags
            _ = try cursor.readUInt16() // module_version_index
            let requiresCount = Int(try cursor.readUInt16())
            var transitive: [String] = []
            for _ in 0..<requiresCount {
                let required = try pool.moduleName(at: try cursor.readUInt16())
                let flags = try cursor.readUInt16()
                _ = try cursor.readUInt16() // requires_version_index
                if flags & 0x0020 != 0 { transitive.append(required) }
            }
            var exports = Set<String>()
            for _ in 0..<(try cursor.readUInt16()) {
                let packageIndex = try cursor.readUInt16()
                _ = try cursor.readUInt16() // exports_flags
                let targets = try cursor.readUInt16()
                cursor.offset += Int(targets) * 2
                if targets == 0 { exports.insert(try pool.packageName(at: packageIndex).replacingOccurrences(of: "/", with: ".")) }
            }
            return ClassModuleInfo(name: moduleName, requiresTransitive: transitive, exports: exports)
        }
        return nil
    }

    /// The packages a `module-info.class` exports to every module (JVMS §4.7.25 `Module`
    /// attribute; qualified `exports … to …` are left out), dotted. `nil` when the bytes carry no
    /// `Module` attribute.
    public static func unqualifiedExports(ofModuleInfo bytes: Data) throws -> Set<String>? {
        var cursor = BinaryCursor(bytes)
        guard try cursor.readUInt32() == 0xCAFE_BABE else { throw ClassFileError.badMagic }
        _ = try cursor.readUInt16()
        _ = try cursor.readUInt16()
        let pool = try ConstantPool(reading: &cursor)
        _ = try cursor.readUInt16() // access flags
        _ = try cursor.readUInt16() // this_class
        _ = try cursor.readUInt16() // super_class
        // A module-info has no interfaces, fields or methods (JVMS §4.1).
        guard try cursor.readUInt16() == 0, try cursor.readUInt16() == 0, try cursor.readUInt16() == 0 else { return nil }
        let attributeCount = try cursor.readUInt16()
        for _ in 0..<attributeCount {
            let name = (try? pool.utf8(at: try cursor.readUInt16())) ?? ""
            let length = Int(try cursor.readUInt32())
            let end = cursor.offset + length
            defer { cursor.offset = end }
            guard name == "Module" else { continue }
            cursor.offset += 6 // module_name_index, module_flags, module_version_index
            let requiresCount = Int(try cursor.readUInt16())
            cursor.offset += requiresCount * 6
            var exports = Set<String>()
            for _ in 0..<(try cursor.readUInt16()) {
                let packageIndex = try cursor.readUInt16()
                _ = try cursor.readUInt16() // exports_flags
                let targets = try cursor.readUInt16()
                cursor.offset += Int(targets) * 2
                if targets == 0 { exports.insert(try pool.packageName(at: packageIndex).replacingOccurrences(of: "/", with: ".")) }
            }
            return exports
        }
        return nil
    }
}

/// A forward-only cursor over class-file bytes, big-endian per JVMS.
struct BinaryCursor {
    let data: [UInt8]
    var offset: Int = 0

    init(_ data: Data) {
        self.data = [UInt8](data)
    }

    mutating func readUInt8() throws -> UInt8 {
        guard offset < data.count else { throw ClassFileError.truncated }
        defer { offset += 1 }
        return data[offset]
    }

    mutating func readUInt16() throws -> UInt16 {
        guard offset + 2 <= data.count else { throw ClassFileError.truncated }
        let value = (UInt16(data[offset]) << 8) | UInt16(data[offset + 1])
        offset += 2
        return value
    }

    mutating func readUInt32() throws -> UInt32 {
        guard offset + 4 <= data.count else { throw ClassFileError.truncated }
        var value: UInt32 = 0
        for i in 0..<4 { value = (value << 8) | UInt32(data[offset + i]) }
        offset += 4
        return value
    }

    mutating func readBytes(_ count: Int) throws -> [UInt8] {
        guard offset + count <= data.count else { throw ClassFileError.truncated }
        defer { offset += count }
        return Array(data[offset..<(offset + count)])
    }
}

/// The JVM constant pool (JVMS §4.4). Only the tags relevant to stub extraction are decoded fully;
/// unrecognized/irrelevant ones (integers, floats, method handles, dynamic constants, etc.) are
/// skipped structurally so the cursor stays in sync, but their contents aren't kept.
struct ConstantPool {
    private enum Entry {
        case utf8(String)
        case classRef(nameIndex: UInt16)
        /// `CONSTANT_Package` (module-info only), the internal-form package name's index.
        case packageRef(nameIndex: UInt16)
        /// `CONSTANT_Module` (module-info only), the module name's UTF-8 index.
        case moduleRef(nameIndex: UInt16)
        case other
        /// Long/Double entries occupy two consecutive pool slots (JVMS §4.4.5); the following index
        /// is unusable and must be skipped by the reader.
        case wide
    }

    private var entries: [Entry] = [.other] // index 0 is unused

    init(reading cursor: inout BinaryCursor) throws {
        let count = try cursor.readUInt16()
        var i: UInt16 = 1
        while i < count {
            let tag = try cursor.readUInt8()
            switch tag {
            case 1: // Utf8
                let length = try cursor.readUInt16()
                let bytes = try cursor.readBytes(Int(length))
                entries.append(.utf8(Self.decodeModifiedUTF8(bytes)))
            case 7: // Class
                let nameIndex = try cursor.readUInt16()
                entries.append(.classRef(nameIndex: nameIndex))
            case 20: // Package
                entries.append(.packageRef(nameIndex: try cursor.readUInt16()))
            case 8, 16: // String, MethodType
                _ = try cursor.readUInt16()
                entries.append(.other)
            case 19: // Module
                entries.append(.moduleRef(nameIndex: try cursor.readUInt16()))
            case 15: // MethodHandle
                _ = try cursor.readUInt8()
                _ = try cursor.readUInt16()
                entries.append(.other)
            case 3, 4: // Integer, Float
                _ = try cursor.readUInt32()
                entries.append(.other)
            case 5, 6: // Long, Double
                _ = try cursor.readUInt32()
                _ = try cursor.readUInt32()
                entries.append(.other)
                entries.append(.wide)
                i += 1
            case 9, 10, 11, 12, 17, 18: // Fieldref, Methodref, InterfaceMethodref, NameAndType, Dynamic, InvokeDynamic
                _ = try cursor.readUInt16()
                _ = try cursor.readUInt16()
                entries.append(.other)
            default:
                throw ClassFileError.unsupportedConstantTag(tag)
            }
            i += 1
        }
    }

    func utf8(at index: UInt16) throws -> String {
        guard index > 0, Int(index) < entries.count, case .utf8(let s) = entries[Int(index)] else {
            throw ClassFileError.badConstantPoolIndex(Int(index))
        }
        return s
    }

    func packageName(at index: UInt16) throws -> String {
        guard index > 0, Int(index) < entries.count, case .packageRef(let nameIndex) = entries[Int(index)] else {
            throw ClassFileError.badConstantPoolIndex(Int(index))
        }
        return try utf8(at: nameIndex)
    }

    func moduleName(at index: UInt16) throws -> String {
        guard index > 0, Int(index) < entries.count, case .moduleRef(let nameIndex) = entries[Int(index)] else {
            throw ClassFileError.badConstantPoolIndex(Int(index))
        }
        return try utf8(at: nameIndex)
    }

    func className(at index: UInt16) throws -> String {
        guard index > 0, Int(index) < entries.count, case .classRef(let nameIndex) = entries[Int(index)] else {
            throw ClassFileError.badConstantPoolIndex(Int(index))
        }
        return try utf8(at: nameIndex)
    }

    /// The JVM's modified UTF-8 differs from standard UTF-8 only for the NUL character and
    /// supplementary-plane characters; for the identifiers/descriptors read here (ASCII/BMP), a
    /// direct UTF-8 decode is correct and avoids implementing the full 6-byte surrogate encoding.
    private static func decodeModifiedUTF8(_ bytes: [UInt8]) -> String {
        String(decoding: bytes, as: UTF8.self)
    }
}
