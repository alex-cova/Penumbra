import Foundation

/// The targets of one package and what each depends on. A dependency that is another target of the
/// package is drawn as a project dependency; one that is a product of an external package is a
/// library. Dependencies the manifest names but this reading cannot place appear as libraries too.
enum IDESwiftPMDiagram {
    private struct Package: Decodable {
        let identity: String?
        let name: String
        let url: String?
        let version: String?
        let dependencies: [Package]

        var key: String { identity ?? url ?? name }
    }

    nonisolated static func resolvedPackages(_ data: Data, title: String) throws -> IDEDiagramLoad {
        let root = try JSONDecoder().decode(Package.self, from: data)
        let limit = 400
        var nodes: [IDEDiagramNode] = []
        var edges: [IDEDiagramEdge] = []
        var ids: [String: UUID] = [:]
        var links: [String: Set<String>] = [:]
        var omitted = false
        var pending: [(package: Package, parent: String?)] = [(root, nil)]
        while let (package, parent) = pending.popLast() {
            if ids[package.key] == nil {
                guard nodes.count < limit else {
                    omitted = true
                    continue
                }
                let version = package.version.flatMap { $0 == "unspecified" ? nil : $0 }
                let node = IDEDiagramNode(
                    key: "swiftpm-package:\(package.key)", kind: parent == nil ? .project : .library,
                    title: package.name, subtitle: parent == nil ? "root package" : version ?? "local package"
                )
                nodes.append(node)
                ids[package.key] = node.id
            }
            if let parent, let source = ids[parent], let destination = ids[package.key],
               links[parent, default: []].insert(package.key).inserted {
                edges.append(IDEDiagramEdge(sourceID: source, destinationID: destination, kind: .libraryDependency, label: ""))
            }
            pending.append(contentsOf: package.dependencies.reversed().map { ($0, package.key) })
        }
        let document = IDEDiagramDocument(meta: .init(title: title), canvas: IDEDiagramDocument.defaultCanvas, nodes: nodes, edges: edges)
        return IDEDiagramLoad(document: document, notice: omitted ? "Showing the first \(limit) packages." : nil)
    }

    static func document(manifest: IDESwiftPMManifest, title: String) -> IDEDiagramDocument {
        var nodes: [IDEDiagramNode] = []
        var ids: [String: UUID] = [:]
        var edges: [IDEDiagramEdge] = []
        for target in manifest.targets {
            let node = IDEDiagramNode(
                key: "swiftpm:\(target.name)", kind: .project, title: target.name, subtitle: target.kind.rawValue
            )
            nodes.append(node)
            ids[target.name] = node.id
        }
        for target in manifest.targets {
            guard let source = ids[target.name] else { continue }
            for dependency in target.dependencies {
                let destination: UUID
                let kind: IDEDiagramEdgeKind
                if let existing = ids[dependency] {
                    destination = existing
                    kind = manifest.target(named: dependency) != nil ? .projectDependency : .libraryDependency
                } else {
                    let node = IDEDiagramNode(
                        key: "swiftpm-dep:\(dependency)", kind: .library, title: dependency, subtitle: "package product"
                    )
                    nodes.append(node)
                    ids[dependency] = node.id
                    destination = node.id
                    kind = .libraryDependency
                }
                edges.append(IDEDiagramEdge(sourceID: source, destinationID: destination, kind: kind, label: ""))
            }
        }
        return IDEDiagramDocument(meta: .init(title: title), canvas: IDEDiagramDocument.defaultCanvas, nodes: nodes, edges: edges)
    }
}
