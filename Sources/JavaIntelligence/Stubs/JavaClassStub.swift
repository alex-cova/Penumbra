import Foundation

public enum JavaTypeKind: UInt8, Hashable, Sendable {
    case classKind
    case interfaceKind
    case enumKind
    case recordKind
    case annotationKind
}

/// Where a stub's data came from, so the index can order results (source > JAR > JDK) and so a
/// completion provider can jump to the declaration when it's a source file.
public enum JavaStubOrigin: Hashable, Sendable {
    /// A class file inside the running JDK (ct.sym or jmods), identified by its module.
    case jdkModule(String)
    /// A class file inside a resolved dependency JAR, identified by the JAR's path.
    case jar(URL)
    /// A `.java` source file, identified by its URL and the byte range of the declaration name.
    case source(URL, nameRange: Range<Int>)
}

/// Visibility/behavior flags relevant to completion, decoded from `access_flags` plus modifiers
/// parsed from source.
public struct JavaModifiers: OptionSet, Hashable, Sendable {
    public let rawValue: UInt16
    public init(rawValue: UInt16) { self.rawValue = rawValue }

    public static let publicFlag = JavaModifiers(rawValue: 1 << 0)
    public static let privateFlag = JavaModifiers(rawValue: 1 << 1)
    public static let protectedFlag = JavaModifiers(rawValue: 1 << 2)
    public static let staticFlag = JavaModifiers(rawValue: 1 << 3)
    public static let finalFlag = JavaModifiers(rawValue: 1 << 4)
    public static let abstractFlag = JavaModifiers(rawValue: 1 << 5)
    public static let synthetic = JavaModifiers(rawValue: 1 << 6)
    public static let bridge = JavaModifiers(rawValue: 1 << 7)
    public static let varargs = JavaModifiers(rawValue: 1 << 8)
    public static let deprecatedFlag = JavaModifiers(rawValue: 1 << 9)
    public static let defaultMethod = JavaModifiers(rawValue: 1 << 10)
    public static let enumConstant = JavaModifiers(rawValue: 1 << 11)

    /// Package-private is "none of public/private/protected".
    public var isPackagePrivate: Bool {
        !contains(.publicFlag) && !contains(.privateFlag) && !contains(.protectedFlag)
    }
}

public struct JavaParameterStub: Hashable, Sendable {
    public let name: String?
    public let type: JavaTypeRef
    /// What an annotation on the parameter promises about what a caller may pass (`@NonNull` forbids `null`); nil when it has none.
    public let nullness: JavaDeclaredNullness?

    public init(name: String?, type: JavaTypeRef, nullness: JavaDeclaredNullness? = nil) {
        self.name = name
        self.type = type
        self.nullness = nullness
    }
}

/// What a nullness annotation on a method's result promises, as recorded in a stub. Read from source (`@Nullable String f()`)
/// and from class files (declaration annotations, and JSpecify-style type annotations on the return type), so a call
/// to a method in another file or a dependency can be judged without parsing its declaration.
public enum JavaDeclaredNullness: UInt8, Hashable, Sendable {
    case nullable = 1
    case nonNull = 2
    /// The method's own body shows a null, but a class of its package could override it (a package-private instance method
    /// is overridden only inside its package). Not a promise: a caller lifts it to `.nullable` only after the index shows
    /// that no class of that package below the declaring class overrides it, and until then it is treated as saying nothing.
    case nullableIfNotOverridden = 3

    /// The nullness an annotation named `simpleName` promises (any package: JetBrains, JSpecify, `javax.annotation`, Spring,
    /// Checker Framework and AndroidX all use these names alike), or nil for any other annotation.
    public static func forAnnotation(named simpleName: String) -> JavaDeclaredNullness? {
        switch simpleName {
        case "Nullable", "CheckForNull", "NullableDecl", "NullableType": return .nullable
        case "NonNull", "NotNull", "Nonnull", "NonNullDecl", "NonNullType": return .nonNull
        default: return nil
        }
    }
}

/// The names that let a caller skip resolving almost every call and field access: only a name some stub promises something
/// about can reach a verdict. Kept per shard in its header, unioned by `JavaIndex`.
public struct JavaNullnessNames: Sendable, Equatable {
    /// Methods whose result is `@Nullable`.
    public var nullableMethods: Set<String> = []
    /// Fields that are `@Nullable`.
    public var nullableFields: Set<String> = []
    /// Methods with a `@NonNull` parameter, and, for a constructor, the class's simple name.
    public var nonNullParameters: Set<String> = []
    /// Methods with a `@Contract`.
    public var contractMethods: Set<String> = []

    public init(
        nullableMethods: Set<String> = [], nullableFields: Set<String> = [], nonNullParameters: Set<String> = [], contractMethods: Set<String> = []
    ) {
        self.nullableMethods = nullableMethods
        self.nullableFields = nullableFields
        self.nonNullParameters = nonNullParameters
        self.contractMethods = contractMethods
    }

    public var isEmpty: Bool { nullableMethods.isEmpty && nullableFields.isEmpty && nonNullParameters.isEmpty && contractMethods.isEmpty }

    public mutating func formUnion(_ other: JavaNullnessNames) {
        nullableMethods.formUnion(other.nullableMethods)
        nullableFields.formUnion(other.nullableFields)
        nonNullParameters.formUnion(other.nonNullParameters)
        contractMethods.formUnion(other.contractMethods)
    }

    /// Adds what `stub` promises.
    public mutating func add(_ stub: JavaClassStub) {
        for field in stub.fields where field.nullness == .nullable { nullableFields.insert(field.name) }
        for method in stub.methods {
            if method.returnNullness == .nullable || method.returnNullness == .nullableIfNotOverridden, !method.isConstructor {
                nullableMethods.insert(method.name)
            }
            if method.contract != nil, !method.isConstructor { contractMethods.insert(method.name) }
            if method.parameters.contains(where: { $0.nullness == .nonNull }) {
                nonNullParameters.insert(method.isConstructor ? stub.simpleName : method.name)
            }
        }
    }
}

public struct JavaMethodStub: Hashable, Sendable {
    public let name: String
    public let typeParameters: [JavaTypeParameter]
    public let parameters: [JavaParameterStub]
    public let returnType: JavaTypeRef
    public let thrownTypes: [JavaTypeRef]
    public let modifiers: JavaModifiers
    public let isConstructor: Bool
    public let javadoc: String?
    /// What an annotation on the method promises about its result; nil when it has none.
    public let returnNullness: JavaDeclaredNullness?
    /// The text of a `@Contract("…")` annotation (JetBrains), the clause language `JavaContract` reads; nil when there is none.
    public let contract: String?

    public init(
        name: String,
        typeParameters: [JavaTypeParameter] = [],
        parameters: [JavaParameterStub],
        returnType: JavaTypeRef,
        thrownTypes: [JavaTypeRef] = [],
        modifiers: JavaModifiers,
        isConstructor: Bool = false,
        javadoc: String? = nil,
        returnNullness: JavaDeclaredNullness? = nil,
        contract: String? = nil
    ) {
        self.name = name
        self.typeParameters = typeParameters
        self.parameters = parameters
        self.returnType = returnType
        self.thrownTypes = thrownTypes
        self.modifiers = modifiers
        self.isConstructor = isConstructor
        self.javadoc = javadoc
        self.returnNullness = returnNullness
        self.contract = contract
    }

    /// A short IntelliJ-style signature for the completion popup, e.g. "(String s, int n)".
    public var parameterListDisplay: String {
        let parts = parameters.map { p -> String in
            let type = p.type.simpleDisplayName
            if let name = p.name { return "\(type) \(name)" }
            return type
        }
        return "(\(parts.joined(separator: ", ")))"
    }
}

public struct JavaFieldStub: Hashable, Sendable {
    public let name: String
    public let type: JavaTypeRef
    public let modifiers: JavaModifiers
    public let javadoc: String?
    /// What an annotation on the field promises about its value; nil when it has none.
    public let nullness: JavaDeclaredNullness?

    public init(name: String, type: JavaTypeRef, modifiers: JavaModifiers, javadoc: String? = nil, nullness: JavaDeclaredNullness? = nil) {
        self.name = name
        self.type = type
        self.modifiers = modifiers
        self.javadoc = javadoc
        self.nullness = nullness
    }
}

/// A parsed, decoded view of one Java class/interface/enum/record/annotation, independent of
/// whether it came from a `.class` file, a `.jar`, or a `.java` source file.
public struct JavaClassStub: Hashable, Sendable {
    /// Binary/erased name using '$' for nested types, e.g. "java.util.Map$Entry".
    public let binaryName: String
    /// Qualified source name using '.' throughout, e.g. "java.util.Map.Entry".
    public let qualifiedName: String
    public let simpleName: String
    public let packageName: String
    /// The qualified name of the immediately enclosing type, if this is a (non-local, non-anonymous)
    /// nested type.
    public let outerQualifiedName: String?
    public let kind: JavaTypeKind
    public let modifiers: JavaModifiers
    public let typeParameters: [JavaTypeParameter]
    public let superclass: JavaTypeRef?
    public let interfaces: [JavaTypeRef]
    public let fields: [JavaFieldStub]
    public let methods: [JavaMethodStub]
    public let innerTypeNames: [String]
    public let origin: JavaStubOrigin
    public let javadoc: String?

    public init(
        binaryName: String,
        qualifiedName: String,
        simpleName: String,
        packageName: String,
        outerQualifiedName: String? = nil,
        kind: JavaTypeKind,
        modifiers: JavaModifiers,
        typeParameters: [JavaTypeParameter] = [],
        superclass: JavaTypeRef? = nil,
        interfaces: [JavaTypeRef] = [],
        fields: [JavaFieldStub] = [],
        methods: [JavaMethodStub] = [],
        innerTypeNames: [String] = [],
        origin: JavaStubOrigin,
        javadoc: String? = nil
    ) {
        self.binaryName = binaryName
        self.qualifiedName = qualifiedName
        self.simpleName = simpleName
        self.packageName = packageName
        self.outerQualifiedName = outerQualifiedName
        self.kind = kind
        self.modifiers = modifiers
        self.typeParameters = typeParameters
        self.superclass = superclass
        self.interfaces = interfaces
        self.fields = fields
        self.methods = methods
        self.innerTypeNames = innerTypeNames
        self.origin = origin
        self.javadoc = javadoc
    }

    public var isDeprecated: Bool { modifiers.contains(.deprecatedFlag) }

    /// The same stub with a different immediate owner. Local-class stubs are built under a
    /// site-keyed prefix; private access needs the real enclosing type on this chain.
    func withOuterQualifiedName(_ outerQualifiedName: String?) -> JavaClassStub {
        JavaClassStub(
            binaryName: binaryName, qualifiedName: qualifiedName, simpleName: simpleName, packageName: packageName,
            outerQualifiedName: outerQualifiedName, kind: kind, modifiers: modifiers, typeParameters: typeParameters,
            superclass: superclass, interfaces: interfaces, fields: fields, methods: methods, innerTypeNames: innerTypeNames,
            origin: origin, javadoc: javadoc
        )
    }
}

extension JavaClassStub {
    /// This stub with another origin, every other field shared. Used when a source stub's byte
    /// range moves because text before it was edited (``JavaStubReuse``).
    func withOrigin(_ origin: JavaStubOrigin) -> JavaClassStub {
        JavaClassStub(
            binaryName: binaryName, qualifiedName: qualifiedName, simpleName: simpleName, packageName: packageName,
            outerQualifiedName: outerQualifiedName, kind: kind, modifiers: modifiers, typeParameters: typeParameters,
            superclass: superclass, interfaces: interfaces, fields: fields, methods: methods, innerTypeNames: innerTypeNames,
            origin: origin, javadoc: javadoc
        )
    }
}
