import Foundation

/// Which packages can't lose their single imports to an `import p.*;` without changing what a name means. A single-type
/// import wins over the file's own package and `java.lang`; an on-demand one does not, and two on-demand
/// imports that share a name make it ambiguous (JLS 6.4.1, 7.5.2).
enum JavaImportConflicts {
    static func unsafeStarContainers(
        in source: String, index: JavaIndex, policy: JavaImportPolicy = .intellij
    ) async -> Set<String> {
        guard let tree = JavaSyntaxParser().parse(source) else {
            return []
        }
        let entries = JavaImportList(tree: tree).entries
        let package = JavaSourceStubBuilder.build(tree: tree, url: URL(fileURLWithPath: "/__imports__.java")).packageName

        let singles = entries.filter { !$0.isOnDemand && !$0.isStatic }
        let singleNames = Set(singles.map { String($0.qualifiedName.split(separator: ".").last ?? "") })
        // Only a package whose single imports could go can change anything: enough to collapse, or already starred.
        let grouped = Dictionary(grouping: singles) { JavaImportOrganizer.importContainer($0.qualifiedName) }
        let stars = Set(entries.filter { $0.isOnDemand && !$0.isStatic }.map(\.qualifiedName))
        let containers = Set(grouped.filter { $0.value.count >= policy.classStarThreshold || stars.contains($0.key) }.keys)
            .filter { !$0.isEmpty }
        let staticContainers = Set(entries.filter { !$0.isOnDemand && $0.isStatic }
            .map { JavaImportOrganizer.importContainer($0.qualifiedName) })
        guard !containers.isEmpty || !staticContainers.isEmpty else {
            return []
        }
        let used = JavaUnusedImports.referencedSimpleNames(in: tree)

        var declarations: [String: [String]] = [:]
        for name in used {
            declarations[name] = await index.classes(simpleName: name).map { $0.outerQualifiedName ?? $0.packageName }
        }

        var unsafe = Set<String>()
        for container in containers {
            let others = stars.union(containers).subtracting([container])
            for name in used {
                guard let owners = declarations[name], owners.contains(container) else { continue }
                let singleFromHere = singles.contains { $0.qualifiedName == "\(container).\(name)" }
                if singleFromHere {
                    // Losing the single import would hand the name to the package, `java.lang` or another star.
                    let rivals = Set(owners).subtracting([container])
                    if rivals.contains(package) || rivals.contains("java.lang") || !rivals.isDisjoint(with: others) {
                        unsafe.insert(container)
                    }
                } else if !singleNames.contains(name), !owners.contains(package),
                          owners.contains("java.lang") && container != "java.lang" || !Set(owners).isDisjoint(with: others) {
                    // The name comes from somewhere on demand already; a second source makes it ambiguous.
                    unsafe.insert(container)
                }
            }
        }
        // Static members: without the classes' member lists, any other static star may clash.
        let staticStars = entries.filter { $0.isOnDemand && $0.isStatic }.map(\.qualifiedName)
        unsafe.formUnion(staticContainers.filter { container in staticStars.contains { $0 != container } })
        return unsafe
    }
}
