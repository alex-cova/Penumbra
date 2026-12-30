import Foundation

/// Whether an expression gives the same value however often and whenever it runs: literals, `static final`
/// fields, operators over them, and immutable values built from them. Only such an expression can move into a
/// field that is initialized once without changing what the program does.
struct JavaConstantExpression {
    let context: JavaResolutionContext
    let fileStubs: JavaSourceFileStubs
    let index: JavaIndex
    let locals: Set<String>

    private static let literals: Set<String> = [
        "decimal_integer_literal", "hex_integer_literal", "octal_integer_literal", "binary_integer_literal",
        "decimal_floating_point_literal", "hex_floating_point_literal", "character_literal", "string_literal",
        "true", "false", "null_literal", "class_literal"
    ]
    private static let operators: Set<String> = [
        "parenthesized_expression", "unary_expression", "binary_expression", "ternary_expression"
    ]
    /// Factory methods whose results are immutable, so sharing one instance changes nothing.
    private static let immutableFactories: [String: Set<String>] = [
        "java.util.List": ["of"], "java.util.Set": ["of"], "java.util.Map": ["of", "entry", "ofEntries"],
        "java.util.regex.Pattern": ["compile"],
        "java.time.Duration": ["of", "ofDays", "ofHours", "ofMinutes", "ofSeconds", "ofMillis", "ofNanos", "parse"],
        "java.time.format.DateTimeFormatter": ["ofPattern"],
        "java.math.BigDecimal": ["valueOf"], "java.math.BigInteger": ["valueOf"],
        "java.net.URI": ["create"], "java.util.UUID": ["fromString"],
        "java.nio.file.Path": ["of"], "java.nio.file.Paths": ["get"],
        "org.slf4j.LoggerFactory": ["getLogger"], "java.util.logging.Logger": ["getLogger"]
    ]
    private static let immutableClasses: Set<String> = ["java.math.BigDecimal", "java.math.BigInteger"]

    /// Literals and operators over them: Java reads these as constants even before the field is initialized.
    static func isCompileTimeConstant(_ node: SyntaxNode) -> Bool {
        if operators.contains(node.type) {
            return node.namedChildren.filter { !$0.isExtra }.allSatisfy(isCompileTimeConstant)
        }
        return literals.contains(node.type) && !["null_literal", "class_literal"].contains(node.type)
    }

    func isConstant(_ node: SyntaxNode) async -> Bool {
        if Self.literals.contains(node.type) {
            return true
        }
        if Self.operators.contains(node.type) {
            return await allConstant(node.namedChildren)
        }
        switch node.type {
        case "cast_expression":
            guard let value = node.child(byFieldName: "value") else {
                return false
            }
            return await isConstant(value)
        case "identifier":
            return await isConstantName(node.text)
        case "field_access":
            guard let object = node.child(byFieldName: "object"), let field = node.child(byFieldName: "field"),
                  let owner = await typeName(object) else {
                return false
            }
            return await fieldKind(field.text, in: owner) == .constant
        case "method_invocation":
            return await isImmutableValue(node)
        case "object_creation_expression":
            return await isImmutableInstance(node)
        default:
            return false
        }
    }

    /// A call of a factory in ``immutableFactories`` with constant arguments.
    private func isImmutableValue(_ node: SyntaxNode) async -> Bool {
        guard let object = node.child(byFieldName: "object"), let name = node.child(byFieldName: "name"),
              let arguments = node.child(byFieldName: "arguments"), let owner = await typeName(object),
              Self.immutableFactories[owner]?.contains(name.text) == true else {
            return false
        }
        return await allConstant(arguments.namedChildren)
    }

    private func isImmutableInstance(_ node: SyntaxNode) async -> Bool {
        guard let type = node.child(byFieldName: "type"), let arguments = node.child(byFieldName: "arguments"),
              node.namedChildren(ofType: "class_body").isEmpty, let owner = await qualifiedName(type.text),
              Self.immutableClasses.contains(owner) else {
            return false
        }
        return await allConstant(arguments.namedChildren)
    }

    private func allConstant(_ nodes: [SyntaxNode]) async -> Bool {
        for node in nodes where !node.isExtra {
            guard await isConstant(node) else {
                return false
            }
        }
        return true
    }

    private func isConstantName(_ name: String) async -> Bool {
        guard !locals.contains(name) else {
            return false
        }
        for type in context.enclosingTypeQualifiedNames {
            let kind = await fieldKind(name, in: type)
            if kind != .absent {
                return kind == .constant
            }
        }
        for entry in context.imports where entry.isStatic {
            var owner = entry.qualifiedName
            if !entry.isOnDemand {
                guard owner.hasSuffix(".\(name)") else { continue }
                owner = String(owner.dropLast(name.count + 1))
            }
            if await fieldKind(name, in: owner) == .constant {
                return true
            }
        }
        return false
    }

    /// The class `node` names, when it names a type rather than a variable.
    private func typeName(_ node: SyntaxNode) async -> String? {
        if node.type == "identifier" {
            guard !locals.contains(node.text) else {
                return nil
            }
            for type in context.enclosingTypeQualifiedNames where await fieldKind(node.text, in: type) != .absent {
                return nil
            }
        } else if node.type != "field_access" {
            return nil
        }
        return await qualifiedName(node.text)
    }

    private func qualifiedName(_ written: String) async -> String? {
        if Self.immutableFactories[written] != nil || Self.immutableClasses.contains(written) {
            return written
        }
        let resolved = await JavaTypeResolver.resolve(
            .unresolved(simpleName: written, arguments: []), context: context, index: index
        )
        if case .classType(let name, _, _) = resolved {
            return name
        }
        return await index.classStub(qualifiedName: written)?.qualifiedName
    }

    private enum FieldKind {
        case constant, variable, absent
    }

    /// How `type`, or a supertype it inherits `name` from, declares a field of that name.
    private func fieldKind(_ name: String, in type: String, depth: Int = 0) async -> FieldKind {
        var found = fileStubs.classes.first { $0.qualifiedName == type }
        if found == nil {
            found = await index.classStub(qualifiedName: type)
        }
        guard depth < 8, let stub = found else {
            return .absent
        }
        if let field = stub.fields.first(where: { $0.name == name }) {
            let isConstant = stub.kind == .interfaceKind || field.modifiers.isSuperset(of: [.staticFlag, .finalFlag])
                || field.modifiers.contains(.enumConstant)
            return isConstant ? .constant : .variable
        }
        for supertype in [stub.superclass].compactMap({ $0 }) + stub.interfaces {
            let resolved = await JavaTypeResolver.resolve(supertype, context: context, index: index)
            guard case .classType(let qualified, _, _) = resolved else {
                continue
            }
            let inherited = await fieldKind(name, in: qualified, depth: depth + 1)
            if inherited != .absent {
                return inherited
            }
        }
        return .absent
    }
}
