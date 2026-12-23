import Foundation
import XcodeProjectFormat

/// What Umbra knows about an Xcode project: its targets, configurations and where its sources are.
/// Read without running anything: `project.xcproj` (Xcode 27's JSON5) through XcodeProjectFormat,
/// and the older `project.pbxproj` (an ASCII property list) through `PropertyListSerialization`.
struct IDEXcodeProjectModel: Equatable, Sendable {
    enum Format: String, Sendable {
        /// `project.xcproj`, Xcode 27's JSON5 format.
        case xcproj
        /// `project.pbxproj`, the property-list format.
        case pbxproj
    }

    enum TargetKind: String, Sendable {
        case application
        case commandLineTool
        case framework
        case library
        case bundle
        case test
        case appExtension
        case other

        init(productType: String?) {
            switch productType {
            case "com.apple.product-type.application", "com.apple.product-type.application.on-demand-install-capable":
                self = .application
            case "com.apple.product-type.tool": self = .commandLineTool
            case "com.apple.product-type.framework", "com.apple.product-type.framework.static": self = .framework
            case "com.apple.product-type.library.static", "com.apple.product-type.library.dynamic": self = .library
            case "com.apple.product-type.bundle": self = .bundle
            case "com.apple.product-type.bundle.unit-test", "com.apple.product-type.bundle.ui-testing": self = .test
            case .some(let type) where type.hasPrefix("com.apple.product-type.app-extension"): self = .appExtension
            default: self = .other
            }
        }

        var systemImage: String {
            switch self {
            case .application: "macwindow"
            case .commandLineTool: "terminal"
            case .framework: "shippingbox"
            case .library: "books.vertical"
            case .bundle: "cube"
            case .test: "checkmark.seal"
            case .appExtension: "puzzlepiece.extension"
            case .other: "cube"
            }
        }
    }

    struct Target: Equatable, Sendable {
        var name: String
        var kind: TargetKind
        var productType: String?
    }

    /// A folder (a synchronized group: everything under it) or one file, and the targets it is in.
    struct SourceRoot: Equatable, Sendable {
        var url: URL
        var isFolder: Bool
        var targets: Set<String>
    }

    /// The names of the targets `file` is compiled in, the most specific root first. Test targets
    /// are left out: a preview is of the code they test.
    func targets(containing file: URL) -> [String] {
        let path = file.standardizedFileURL.path
        var names: [String] = []
        let tests = Set(targets.filter { $0.kind == .test }.map(\.name))
        let matching = sourceRoots.filter { root in
            root.isFolder ? path.hasPrefix(root.url.path + "/") : path == root.url.path
        }.sorted { $0.url.path.count > $1.url.path.count }
        for root in matching {
            for name in root.targets.sorted() where !tests.contains(name) && !names.contains(name) { names.append(name) }
        }
        return names
    }

    /// A source file to the target it is compiled in: the native index's module boundaries, as
    /// ``IDESwiftPMManifest`` supplies them for a package. Nil for a file no non-test target holds.
    func moduleResolver() -> @Sendable (URL) -> String? {
        let model = self
        return { model.targets(containing: $0).first }
    }

    /// `<root>/Name.xcodeproj`.
    var projectURL: URL
    var format: Format
    var targets: [Target]
    var configurations: [String]
    /// Standardized paths of the folders and groups that hold sources.
    var sourceDirectories: [URL]
    /// Folders and files that belong to targets, by standardized path: what tells which target a
    /// source file is compiled in.
    var sourceRoots: [SourceRoot] = []
    /// Swift packages the project depends on.
    var packageCount: Int
    /// The workspace the folder is built through, when it has one.
    var workspaceURL: URL?
    /// The workspace's other projects, and the targets found in them.
    var otherProjects: [URL] = []
    var projectOfTarget: [String: URL] = [:]
    var schemes: [IDEXcodeScheme] = []

    var name: String { (workspaceURL ?? projectURL).deletingPathExtension().lastPathComponent }

    /// The project that declares `target`.
    func project(of target: String) -> URL { projectOfTarget[target] ?? projectURL }

    /// The primary project's file.
    var definitionFile: URL {
        projectURL.appendingPathComponent(format == .xcproj ? "project.xcproj" : "project.pbxproj")
    }

    /// The files whose change means the model is stale.
    var definitionFiles: [URL] {
        let projects = ([projectURL] + otherProjects).flatMap { project in
            ["project.xcproj", "project.pbxproj"].map { project.appendingPathComponent($0) }
        }
        return projects + [workspaceURL].compactMap { $0.map(IDEXcodeWorkspace.definitionFile) }
    }

    /// The bytes of ``definitionFiles``, to tell a change from a touch.
    var definitionData: Data {
        definitionFiles.reduce(into: Data()) { data, file in data.append((try? Data(contentsOf: file)) ?? Data()) }
    }

    // MARK: - Finding

    /// The folder's project: the `.xcodeproj` directly inside `root` (with several, the one named
    /// like the folder, else the first by name), else the first one its workspace refers to.
    static func findProject(in root: URL, fileManager: FileManager = .default) -> URL? {
        topLevelProject(in: root, fileManager: fileManager) ?? workspaceProjects(in: root, fileManager: fileManager).first
    }

    /// The workspace's projects, CocoaPods' own left out: its targets are dependencies.
    static func workspaceProjects(in root: URL, fileManager: FileManager = .default) -> [URL] {
        guard let workspace = IDEXcodeWorkspace.find(in: root, fileManager: fileManager) else { return [] }
        return IDEXcodeWorkspace.projects(in: workspace, fileManager: fileManager).filter {
            $0.lastPathComponent != "Pods.xcodeproj" && hasDefinition($0, fileManager: fileManager)
        }
    }

    private static func topLevelProject(in root: URL, fileManager: FileManager) -> URL? {
        guard let entries = try? fileManager.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return nil }
        // Rebuilt from `root`: the listing hands back resolved paths (`/private/var…`), and the
        // project watcher's paths arrive in the root's own spelling.
        let projects = entries
            .filter { $0.pathExtension == "xcodeproj" }
            .map { root.appendingPathComponent($0.lastPathComponent, isDirectory: true) }
            .filter { hasDefinition($0, fileManager: fileManager) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        return projects.first { $0.deletingPathExtension().lastPathComponent == root.lastPathComponent }
            ?? projects.first
    }

    private static func hasDefinition(_ project: URL, fileManager: FileManager) -> Bool {
        fileManager.fileExists(atPath: project.appendingPathComponent("project.xcproj").path)
            || fileManager.fileExists(atPath: project.appendingPathComponent("project.pbxproj").path)
    }

    // MARK: - Loading

    /// The model of the folder: its project, or everything its workspace refers to, with the
    /// schemes. A workspace's first project with a program is the primary one.
    static func load(root: URL) throws -> IDEXcodeProjectModel {
        let workspace = IDEXcodeWorkspace.find(in: root)
        var projects = workspaceProjects(in: root)
        if projects.isEmpty, let project = findProject(in: root) { projects = [project] }
        guard let first = projects.first else { throw LoadError.missing }
        let models = try projects.map { try load(projectURL: $0) }
        func hasProgram(_ model: IDEXcodeProjectModel) -> Bool {
            model.targets.contains { $0.kind == .application || $0.kind == .commandLineTool }
        }
        var merged = models.first(where: hasProgram) ?? models.first { $0.projectURL == first } ?? models[0]
        for other in models where other.projectURL != merged.projectURL {
            merged.otherProjects.append(other.projectURL)
            for target in other.targets where !merged.targets.contains(where: { $0.name == target.name }) {
                merged.targets.append(target)
                merged.projectOfTarget[target.name] = other.projectURL
            }
            merged.configurations += other.configurations.filter { !merged.configurations.contains($0) }
            merged.sourceDirectories += other.sourceDirectories
            merged.sourceRoots += other.sourceRoots
            merged.packageCount += other.packageCount
        }
        merged.workspaceURL = workspace
        merged.schemes = IDEXcodeScheme.load(containers: [workspace].compactMap(\.self) + projects)
        return merged
    }

    enum LoadError: LocalizedError {
        case missing
        case unreadable(String)

        var errorDescription: String? {
            switch self {
            case .missing: "The project has no project.xcproj or project.pbxproj."
            case .unreadable(let reason): reason
            }
        }
    }

    /// Reads the project. Prefers `project.xcproj` when both exist, as Xcode 27 does.
    static func load(projectURL: URL) throws -> IDEXcodeProjectModel {
        let xcproj = projectURL.appendingPathComponent("project.xcproj")
        let pbxproj = projectURL.appendingPathComponent("project.pbxproj")
        if let data = try? Data(contentsOf: xcproj) {
            do {
                return model(from: try XCSchema.Project(jsonRepresentation: data), projectURL: projectURL)
            } catch {
                throw LoadError.unreadable(error.localizedDescription)
            }
        }
        if let data = try? Data(contentsOf: pbxproj) {
            return try model(fromPBXProj: data, projectURL: projectURL)
        }
        throw LoadError.missing
    }

    // MARK: project.xcproj

    static func model(from project: XCSchema.Project, projectURL: URL) -> IDEXcodeProjectModel {
        let base = projectURL.deletingLastPathComponent()
        var directories: [URL] = []
        collectDirectories(in: project.topLevelReferences, parent: base, into: &directories)
        var roots: [SourceRoot] = []
        collectSourceRoots(in: project.topLevelReferences, parent: base, into: &roots)
        let targets = project.targets.map { target -> Target in
            let type = target.commonProperties.productTypeID?.rawValue
            return Target(name: target.name, kind: TargetKind(productType: type), productType: type)
        }
        return IDEXcodeProjectModel(
            projectURL: projectURL,
            format: .xcproj,
            targets: targets,
            configurations: project.configurations.map(\.name.name),
            sourceDirectories: directories,
            sourceRoots: roots,
            packageCount: project.packages.count
        )
    }

    /// Folders are file-system trees; a group's own path adds to its parent's.
    private static func collectDirectories(
        in references: [XCSchema.Reference], parent: URL, into result: inout [URL]
    ) {
        for reference in references {
            switch reference {
            case .folder(let folder):
                if let url = resolve(folder.path, parent: parent) { result.append(url) }
            case .group(let group):
                let next = resolve(group.path, parent: parent) ?? parent
                collectDirectories(in: group.children, parent: next, into: &result)
            case .fileReference, .variantGroup, .versionGroup:
                break
            }
        }
    }

    /// Folders with their target membership; a group's own path adds to its parent's.
    private static func collectSourceRoots(
        in references: [XCSchema.Reference], parent: URL, into result: inout [SourceRoot]
    ) {
        for reference in references {
            switch reference {
            case .folder(let folder):
                if let url = resolve(folder.path, parent: parent) {
                    result.append(SourceRoot(url: url, isFolder: true, targets: Set(folder.targets.map(\.targetName))))
                }
            case .group(let group):
                let next = resolve(group.path, parent: parent) ?? parent
                collectSourceRoots(in: group.children, parent: next, into: &result)
            case .fileReference, .variantGroup, .versionGroup:
                break
            }
        }
    }

    private static func resolve(_ path: XCSchema.FilePath, parent: URL) -> URL? {
        guard !path.path.isEmpty else { return nil }
        switch path.base {
        case .group, .project:
            return parent.appendingPathComponent(path.path, isDirectory: true).standardizedFileURL
        case .absolute:
            return URL(fileURLWithPath: path.path, isDirectory: true).standardizedFileURL
        case .sourceRoot, .developer, .buildProducts, .sdk:
            return nil
        }
    }

    // MARK: project.pbxproj

    static func model(fromPBXProj data: Data, projectURL: URL) throws -> IDEXcodeProjectModel {
        let root: [String: Any]
        do {
            guard let parsed = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
                throw LoadError.unreadable("project.pbxproj is not a property list dictionary.")
            }
            root = parsed
        } catch let error as LoadError {
            throw error
        } catch {
            throw LoadError.unreadable("Couldn't read project.pbxproj.")
        }
        let objects = root["objects"] as? [String: [String: Any]] ?? [:]

        let targets = objects.values
            .filter { $0["isa"] as? String == "PBXNativeTarget" }
            .compactMap { object -> Target? in
                guard let name = object["name"] as? String else { return nil }
                let type = object["productType"] as? String
                return Target(name: name, kind: TargetKind(productType: type), productType: type)
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

        let configurations = objects.values
            .filter { $0["isa"] as? String == "XCBuildConfiguration" }
            .compactMap { $0["name"] as? String }
        var seen = Set<String>()
        let uniqueConfigurations = configurations.sorted().filter { seen.insert($0).inserted }

        let base = projectURL.deletingLastPathComponent()
        let directories = objects.values
            .filter { $0["isa"] as? String == "PBXFileSystemSynchronizedRootGroup" }
            .compactMap { $0["path"] as? String }
            .map { base.appendingPathComponent($0, isDirectory: true).standardizedFileURL }
            .sorted { $0.path < $1.path }

        let packages = objects.values.filter {
            let isa = $0["isa"] as? String
            return isa == "XCRemoteSwiftPackageReference" || isa == "XCLocalSwiftPackageReference"
        }.count

        let roots = sourceRoots(objects: objects, root: root, base: base)

        return IDEXcodeProjectModel(
            projectURL: projectURL,
            format: .pbxproj,
            targets: targets,
            configurations: uniqueConfigurations,
            sourceDirectories: directories,
            sourceRoots: roots,
            packageCount: packages
        )
    }

    /// Resolves every group and file reference to a path, then reads which targets compile what:
    /// a native target's synchronized groups, and the files of its Sources build phase.
    private static func sourceRoots(objects: [String: [String: Any]], root: [String: Any], base: URL) -> [SourceRoot] {
        func children(of object: [String: Any]) -> [String] { object["children"] as? [String] ?? [] }
        var paths: [String: URL] = [:]

        func resolve(_ object: [String: Any], parent: URL) -> URL? {
            let path = object["path"] as? String
            let tree = object["sourceTree"] as? String ?? "<group>"
            switch tree {
            case "<absolute>": return path.map { URL(fileURLWithPath: $0).standardizedFileURL }
            case "SOURCE_ROOT": return path.map { base.appendingPathComponent($0).standardizedFileURL } ?? base
            case "<group>": return path.map { parent.appendingPathComponent($0).standardizedFileURL } ?? parent
            default: return nil
            }
        }
        func walk(_ id: String, parent: URL, depth: Int) {
            guard depth < 64, let object = objects[id] else { return }
            if let url = resolve(object, parent: parent) {
                paths[id] = url
                for child in children(of: object) { walk(child, parent: url, depth: depth + 1) }
            }
        }
        if let projectID = root["rootObject"] as? String, let project = objects[projectID],
           let mainGroup = project["mainGroup"] as? String {
            walk(mainGroup, parent: base, depth: 0)
        }

        var byURL: [String: SourceRoot] = [:]
        func add(_ url: URL, folder: Bool, target: String) {
            let key = url.path
            var entry = byURL[key] ?? SourceRoot(url: url, isFolder: folder, targets: [])
            entry.targets.insert(target)
            byURL[key] = entry
        }
        for object in objects.values where object["isa"] as? String == "PBXNativeTarget" {
            guard let name = object["name"] as? String else { continue }
            for id in object["fileSystemSynchronizedGroups"] as? [String] ?? [] {
                if let url = paths[id] { add(url, folder: true, target: name) }
            }
            for phaseID in object["buildPhases"] as? [String] ?? [] {
                guard let phase = objects[phaseID], phase["isa"] as? String == "PBXSourcesBuildPhase" else { continue }
                for fileID in phase["files"] as? [String] ?? [] {
                    guard let reference = objects[fileID]?["fileRef"] as? String, let url = paths[reference] else { continue }
                    add(url, folder: false, target: name)
                }
            }
        }
        return byURL.values.sorted { $0.url.path < $1.url.path }
    }
}
