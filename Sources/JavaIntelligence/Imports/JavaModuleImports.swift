import Foundation

/// `import module M;` (JEP 511) makes every public top-level class that `M` exports, or that a module it
/// requires transitively exports, visible on demand. It loses to any single-type or package import.
enum JavaModuleImports {
    /// `requires transitive` among the JDK's `java.` modules, from `java --describe-module` (JDK 25).
    private static let transitive: [String: [String]] = [
        "java.desktop": ["java.datatransfer", "java.xml"],
        "java.management.rmi": ["java.management", "java.rmi"],
        "java.se": [
            "java.base", "java.compiler", "java.datatransfer", "java.desktop", "java.instrument", "java.logging",
            "java.management", "java.management.rmi", "java.naming", "java.net.http", "java.prefs", "java.rmi",
            "java.scripting", "java.security.jgss", "java.security.sasl", "java.sql", "java.sql.rowset",
            "java.transaction.xa", "java.xml", "java.xml.crypto"
        ],
        "java.sql": ["java.logging", "java.transaction.xa", "java.xml"],
        "java.sql.rowset": ["java.logging", "java.naming", "java.sql"],
        "java.xml.crypto": ["java.xml"]
    ]

    static func modules(importedBy imports: [JavaImportDeclaration]) -> Set<String> {
        var result: Set<String> = []
        var pending = imports.filter(\.isModule).map(\.qualifiedName)
        while let module = pending.popLast() {
            if result.insert(module).inserted {
                pending += transitive[module] ?? []
            }
        }
        return result
    }

    /// The class `simpleName` finds through the module imports, or nil when none or several provide it.
    static func resolve(_ simpleName: String, imports: [JavaImportDeclaration], index: JavaIndex) async -> String? {
        let modules = modules(importedBy: imports)
        guard !modules.isEmpty else {
            return nil
        }
        let found = await index.classes(simpleName: simpleName).filter { stub in
            stub.outerQualifiedName == nil && stub.modifiers.contains(.publicFlag) && isProvided(stub, by: modules)
        }
        return found.count == 1 ? found[0].qualifiedName : nil
    }

    static func isProvided(_ stub: JavaClassStub, by modules: Set<String>) -> Bool {
        switch stub.origin {
        case .jdkModule(let module):
            return modules.contains(module)
        case .jar(let jarURL):
            guard let descriptor = JavaJarModuleCatalog.descriptor(for: jarURL),
                  modules.contains(descriptor.name) else { return false }
            if let exports = descriptor.exports {
                return exports.contains(stub.packageName)
            }
            return true
        case .source:
            return false
        }
    }
}
