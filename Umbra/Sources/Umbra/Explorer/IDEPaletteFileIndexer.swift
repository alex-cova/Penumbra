import Foundation
import JavaIntelligence
import Penumbra

/// Owns the Go to File index and the Go to Package index: walks the project off the main thread,
/// labels each file with its Gradle module, records directories under Java and Kotlin source
/// roots, and republishes both snapshots when files are added, removed or the module layout
/// changes. The previous snapshots keep answering queries while a rebuild runs, so typing in the
/// palette never waits on the disk.
@MainActor
final class IDEPaletteFileIndexer {
    /// The current file snapshot. Empty (never `nil`) before the first build so the palette's Files
    /// tab exists from the start.
    private(set) var index = PaletteFileIndex(entries: [])
    /// Project packages from the same walk. Empty before the first build.
    private(set) var packageIndex = IDEJavaPackageIndex.empty
    /// Called whenever ``index`` is replaced.
    var onIndexChanged: (@MainActor (PaletteFileIndex) -> Void)?

    private var root: URL?
    private var gradleModel: JavaGradleProjectModel?
    private var buildTask: Task<Void, Never>?
    private var generation = 0
    /// Folders the user excluded, relative to the root.
    private var excludedFolders: Set<String> = []
    private var isBuilding = false

    private static let rebuildDebounce: Duration = .milliseconds(300)
    /// Above this many changed paths in one batch (a checkout, a big build) skip the per-path
    /// check and just rebuild.
    private static let batchRebuildThreshold = 500
    /// How many files and folders the index takes from behind symlinked folders, so a link to a huge tree
    /// can't stall it. The project's own files are walked first and are never limited. Tests lower it.
    nonisolated(unsafe) static var linkedItemLimit = 20_000

    func setRoot(_ url: URL?) {
        root = url
        gradleModel = nil
        excludedFolders = []
        // Drop the previous project's files immediately instead of serving them until the walk ends.
        index = PaletteFileIndex(entries: [])
        packageIndex = IDEJavaPackageIndex.empty
        onIndexChanged?(index)
        scheduleRebuild(after: .zero)
    }

    /// The module layout changed (a Gradle sync finished or was cleared).
    func setGradleModel(_ model: JavaGradleProjectModel?) {
        gradleModel = model
        scheduleRebuild(after: .zero)
    }

    /// The folders the user marked as excluded changed.
    func setExcludedFolders(_ folders: Set<String>) {
        guard folders != excludedFolders else { return }
        excludedFolders = folders
        scheduleRebuild(after: .zero)
    }

    /// Reacts to file-system changes: content edits are ignored, added or removed files rebuild.
    func handle(_ batch: IDEProjectWatcher.Batch) {
        guard let root else { return }
        // A build in flight may already have walked past the changed paths.
        if isBuilding {
            scheduleRebuild(after: Self.rebuildDebounce)
            return
        }
        if batch.paths.count > Self.batchRebuildThreshold {
            scheduleRebuild(after: Self.rebuildDebounce)
            return
        }
        // The check stats each path and, for a path that is gone, scans the index for entries under
        // it: off the main actor, since a build or a checkout delivers hundreds of paths at a time.
        // A rebuild scheduled meanwhile (a newer generation) walks after these changes and covers them.
        let generation = generation
        let paths = batch.paths
        let index = index
        let packages = packageIndex
        let excluded = excludedFolders
        Task { [weak self] in
            let changed = await Task.detached(priority: .utility) {
                Self.filesChanged(in: paths, root: root, index: index, packages: packages, excluded: excluded)
            }.value
            guard changed, let self, self.generation == generation, self.root == root else { return }
            self.scheduleRebuild(after: Self.rebuildDebounce)
        }
    }

    // MARK: - Rebuild

    private func scheduleRebuild(after delay: Duration) {
        buildTask?.cancel()
        generation += 1
        let generation = generation
        guard let root else {
            buildTask = nil
            isBuilding = false
            return
        }
        isBuilding = true
        let model = gradleModel
        let excluded = excludedFolders
        buildTask = Task.detached(priority: .userInitiated) { [weak self] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }
            guard !Task.isCancelled else { return }
            let built = Self.buildIndex(root: root, model: model, excluded: excluded)
            guard !Task.isCancelled, let built else { return }
            await self?.publish(built, generation: generation)
        }
    }

    private func publish(_ built: BuiltIndex, generation: Int) {
        guard generation == self.generation else { return }
        index = built.files
        packageIndex = built.packages
        isBuilding = false
        onIndexChanged?(built.files)
    }

    // MARK: - Change detection

    /// Whether `paths` added or removed an indexed file. Touches the disk only for paths the index
    /// can't already explain. Runs off the main actor.
    nonisolated private static func filesChanged(
        in paths: Set<String>,
        root: URL,
        index: PaletteFileIndex,
        packages: IDEJavaPackageIndex,
        excluded: Set<String>
    ) -> Bool {
        let rootPrefix = root.path + "/"
        var outputCache: [String: Bool] = [:]
        for path in paths {
            guard path.hasPrefix(rootPrefix) else { continue }
            let relative = String(path.dropFirst(rootPrefix.count))
            let components = relative.split(separator: "/")
            if components.contains(where: { $0.hasPrefix(".") }) { continue }
            if isInsideBuildOutput(components: components, rootPath: root.path, cache: &outputCache) { continue }
            if excluded.contains(where: { relative == $0 || relative.hasPrefix($0 + "/") }) { continue }

            var isDirectory: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
            let known = index.entry(forPath: path) != nil
            if exists {
                // A directory's files report their own events; only a new file matters.
                if !isDirectory.boolValue, !known { return true }
                // A new link to a folder: nothing behind it reports an event of its own.
                if isDirectory.boolValue, (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) != nil,
                   !index.hasEntries(underRelativeDirectory: relative) {
                    return true
                }
            } else if known || index.hasEntries(underRelativeDirectory: relative) || packages.contains(path: path) {
                return true
            }
        }
        return false
    }

    nonisolated private static func isInsideBuildOutput(components: [Substring], rootPath: String, cache: inout [String: Bool]) -> Bool {
        var parent = rootPath
        for component in components.dropLast() {
            let name = String(component)
            if IDEProjectModel.ignoredDirectoryNames.contains(name) { return true }
            if buildOutputNames.contains(name) {
                let key = parent + "/" + name
                let isOutput = cache[key] ?? isBuildOutput(name: name, parentPath: parent)
                cache[key] = isOutput
                if isOutput { return true }
            }
            parent += "/" + name
        }
        return false
    }

    // MARK: - Walking

    nonisolated private static let buildOutputNames = IDEProjectModel.buildOutputNames

    /// `build`, `out` and `target` are generated output only next to a build script, so a real
    /// package or folder with one of those names in a plain project is still listed.
    nonisolated private static func isBuildOutput(name: String, parentPath: String) -> Bool {
        IDEProjectModel.isBuildOutput(name: name, parentPath: parentPath)
    }

    private struct BuiltIndex: Sendable {
        var files: PaletteFileIndex
        var packages: IDEJavaPackageIndex
    }

    nonisolated private static func buildIndex(root: URL, model: JavaGradleProjectModel?, excluded: Set<String>) -> BuiltIndex? {
        let rootPath = root.path
        let excludedPaths = Set(excluded.map { rootPath + "/" + $0 })
        let resolver = ModuleResolver(rootPath: rootPath, model: model)
        var entries: [PaletteFileIndex.Entry] = []
        var packages: [IDEJavaPackageIndex.Entry] = []
        var defaultPackages: Set<String> = []
        var links: [LinkedFolder] = []
        var remaining = linkedItemLimit
        walk(
            directory: root,
            path: rootPath,
            context: resolver.context(forDirectory: rootPath),
            rootPath: rootPath,
            resolver: resolver,
            excluded: excludedPaths,
            isLinked: false,
            entries: &entries,
            packages: &packages,
            defaultPackages: &defaultPackages,
            links: &links,
            remaining: &remaining
        )

        // Symlinked folders come after the project's own files. Each target is walked once, and not at all
        // when it is inside the project (already listed) or holds the project (a link to `~` or `/`).
        let project = root.resolvingSymlinksInPath().path
        var walked: Set<String> = []
        while !links.isEmpty, remaining > 0, !Task.isCancelled {
            let batch = links.sorted { $0.path < $1.path }
            links = []
            for link in batch {
                let target = URL(fileURLWithPath: link.path).resolvingSymlinksInPath()
                let isInProject = target.path == project || target.path.hasPrefix(project + "/")
                let holdsProject = target.path == "/" || project.hasPrefix(target.path + "/")
                guard !isInProject, !holdsProject, walked.insert(target.path).inserted else { continue }
                walk(
                    directory: target,
                    path: link.path,
                    context: link.context,
                    rootPath: rootPath,
                    resolver: resolver,
                    excluded: excludedPaths,
                    isLinked: true,
                    entries: &entries,
                    packages: &packages,
                    defaultPackages: &defaultPackages,
                    links: &links,
                    remaining: &remaining
                )
            }
        }
        guard !Task.isCancelled else { return nil }
        entries.sort { $0.relativePath < $1.relativePath }
        packages.sort { lhs, rhs in
            if lhs.name != rhs.name { return lhs.name < rhs.name }
            return lhs.relativePath < rhs.relativePath
        }
        return BuiltIndex(files: PaletteFileIndex(entries: entries), packages: IDEJavaPackageIndex(entries: packages))
    }

    nonisolated private static let packageSourceExtensions: Set<String> = ["java", "kt", "kts"]

    /// A symlinked folder found by the walk, spelled by its path in the project.
    private struct LinkedFolder {
        let path: String
        let context: ModuleResolver.Context?
    }

    nonisolated private static func walk(
        directory: URL,
        path: String,
        context: ModuleResolver.Context?,
        rootPath: String,
        resolver: ModuleResolver,
        excluded: Set<String>,
        isLinked: Bool,
        entries: inout [PaletteFileIndex.Entry],
        packages: inout [IDEJavaPackageIndex.Entry],
        defaultPackages: inout Set<String>,
        links: inout [LinkedFolder],
        remaining: inout Int
    ) {
        guard !Task.isCancelled else { return }
        if let sourceRoot = resolver.packageSourceRoot(forDirectory: path, projectRoot: rootPath),
           let entry = IDEJavaPackageIndex.packageEntry(directoryPath: path, projectRoot: rootPath, sourceRoot: sourceRoot) {
            packages.append(entry)
        }
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        for child in children {
            let name = child.lastPathComponent
            if name.hasPrefix(".") { continue }
            let childPath = path + "/" + name
            // Only folders are ever marked, so a match is a folder or a link to one.
            if excluded.contains(childPath) { continue }
            if isLinked {
                guard remaining > 0 else { return }
                remaining -= 1
            }
            let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            var linkTargetIsDirectory: ObjCBool = false
            if values?.isSymbolicLink == true,
               FileManager.default.fileExists(atPath: child.path, isDirectory: &linkTargetIsDirectory),
               linkTargetIsDirectory.boolValue {
                if !IDEProjectModel.ignoredDirectoryNames.contains(name), !isBuildOutput(name: name, parentPath: path) {
                    links.append(LinkedFolder(path: childPath, context: resolver.context(forDirectory: childPath) ?? context))
                }
            } else if values?.isDirectory == true {
                if IDEProjectModel.ignoredDirectoryNames.contains(name) || isBuildOutput(name: name, parentPath: path) {
                    continue
                }
                walk(
                    directory: child,
                    path: childPath,
                    context: resolver.context(forDirectory: childPath) ?? context,
                    rootPath: rootPath,
                    resolver: resolver,
                    excluded: excluded,
                    isLinked: isLinked,
                    entries: &entries,
                    packages: &packages,
                    defaultPackages: &defaultPackages,
                    links: &links,
                    remaining: &remaining
                )
            } else {
                // Behind a link the listing spells the real path; results open by the path in the project.
                let url = isLinked ? URL(fileURLWithPath: childPath) : child
                entries.append(makeEntry(url: url, name: name, directoryPath: path, rootPath: rootPath, context: context))
                if packageSourceExtensions.contains((name as NSString).pathExtension.lowercased()),
                   let sourceRoot = resolver.packageSourceRoot(forDirectory: path, projectRoot: rootPath),
                   path == sourceRoot.path,
                   defaultPackages.insert(sourceRoot.path).inserted {
                    packages.append(IDEJavaPackageIndex.defaultPackage(sourceRoot: sourceRoot, projectRoot: rootPath))
                }
            }
        }
    }

    nonisolated private static func makeEntry(
        url: URL,
        name: String,
        directoryPath: String,
        rootPath: String,
        context: ModuleResolver.Context?
    ) -> PaletteFileIndex.Entry {
        let relativeDirectory = directoryPath.count > rootPath.count ? String(directoryPath.dropFirst(rootPath.count + 1)) : ""
        let relativePath = relativeDirectory.isEmpty ? name : relativeDirectory + "/" + name
        let base = context?.moduleDirectory ?? rootPath
        let location: String
        if directoryPath == base {
            location = "."
        } else if directoryPath.hasPrefix(base + "/") {
            location = String(directoryPath.dropFirst(base.count + 1))
        } else {
            location = relativeDirectory.isEmpty ? "." : relativeDirectory
        }
        return PaletteFileIndex.Entry(
            url: url,
            relativePath: relativePath,
            location: location,
            module: context?.name,
            icon: IDEFileIcon.paletteIcon(forFilename: name),
            sourceRoot: context?.sourceRoot ?? conventionalSourceRoot(relativeDirectory: relativeDirectory)
        )
    }

    nonisolated private static let sourceLanguageDirectories: Set<String> = ["java", "kotlin", "groovy", "scala"]

    /// The Maven / Gradle layout (`src/<set>/java`, `src/<set>/resources`) read from the path
    /// alone, so plain folders and unsynced projects still get IntelliJ's source-root badges.
    nonisolated static func conventionalSourceRoot(relativeDirectory: String) -> PaletteSourceRoot? {
        let components = relativeDirectory.split(separator: "/")
        guard let src = components.lastIndex(of: "src"), src + 2 < components.count else { return nil }
        let isTest = components[src + 1].lowercased().contains("test")
        let kind = String(components[src + 2])
        if kind == "resources" { return isTest ? .testResources : .resources }
        if sourceLanguageDirectories.contains(kind) { return isTest ? .tests : .sources }
        return nil
    }

    // MARK: - Modules

    /// Maps a directory to its IntelliJ-style module label (`root.sub.main`) using the synced
    /// Gradle model. Built once per index build; lookups are prefix checks over a handful of
    /// modules, and only run per directory rather than per file.
    struct ModuleResolver: Sendable {
        struct Context: Sendable {
            /// `sxb-gateway.main` inside a source set, `sxb-gateway` elsewhere in the module.
            let name: String
            /// Module directory in the walk's path space; the location column is relative to it.
            let moduleDirectory: String
            /// Set when the directory is inside one of the model's Java source directories.
            var sourceRoot: PaletteSourceRoot?
        }

        private struct Module: Sendable {
            let directory: String
            let name: String
            let sourceDirectories: [(path: String, sourceSet: String)]
        }

        private let modules: [Module]

        init(rootPath: String, model: JavaGradleProjectModel?) {
            guard let model else {
                modules = []
                return
            }
            let resolvedRoot = URL(fileURLWithPath: rootPath).resolvingSymlinksInPath().path
            // Gradle reports resolved paths; the walk uses the root exactly as the user opened it.
            func toWalkSpace(_ url: URL) -> String {
                let path = url.resolvingSymlinksInPath().path
                guard resolvedRoot != rootPath, path == resolvedRoot || path.hasPrefix(resolvedRoot + "/") else { return path }
                return rootPath + path.dropFirst(resolvedRoot.count)
            }
            let rootName = model.subprojects.first { $0.path == ":" }?.directory.lastPathComponent
                ?? URL(fileURLWithPath: rootPath).lastPathComponent
            modules = model.subprojects.map { subproject in
                let components = [rootName] + subproject.path.split(separator: ":").map(String.init)
                return Module(
                    directory: toWalkSpace(subproject.directory),
                    name: components.joined(separator: "."),
                    sourceDirectories: subproject.sourceSets.flatMap { set in
                        set.sourceDirs.map { (path: toWalkSpace($0), sourceSet: set.name) }
                    }
                )
            }
            .sorted { $0.directory.count > $1.directory.count }
        }

        /// The Java/Kotlin source root containing `path`. A synced model wins; without one, the
        /// `src/<set>/java|kotlin` convention still counts so packages exist before the first sync.
        func packageSourceRoot(forDirectory path: String, projectRoot: String) -> IDEJavaPackageIndex.SourceRoot? {
            if !modules.isEmpty {
                guard let module = modules.first(where: { path == $0.directory || path.hasPrefix($0.directory + "/") }) else {
                    return nil
                }
                var best: (path: String, sourceSet: String)?
                var bestLength = -1
                for source in module.sourceDirectories
                where (path == source.path || path.hasPrefix(source.path + "/")) && source.path.count > bestLength {
                    best = (source.path, source.sourceSet)
                    bestLength = source.path.count
                }
                guard let best else { return nil }
                return IDEJavaPackageIndex.SourceRoot(
                    path: best.path,
                    module: module.name + "." + best.sourceSet,
                    isTest: best.sourceSet.lowercased().contains("test")
                )
            }
            return IDEJavaPackageIndex.conventionalSourceRoot(path: path, projectRoot: projectRoot)
        }

        func context(forDirectory path: String) -> Context? {
            guard let module = modules.first(where: { path == $0.directory || path.hasPrefix($0.directory + "/") }) else {
                return nil
            }
            var sourceSet: String?
            var sourceRoot: PaletteSourceRoot?
            var bestLength = -1
            for source in module.sourceDirectories
            where (path == source.path || path.hasPrefix(source.path + "/")) && source.path.count > bestLength {
                sourceSet = source.sourceSet
                sourceRoot = source.sourceSet.lowercased().contains("test") ? .tests : .sources
                bestLength = source.path.count
            }
            if sourceSet == nil {
                // Resource folders (`src/main/resources`) aren't Java source dirs but belong to the set.
                let sourcePrefix = module.directory + "/src/"
                if path.hasPrefix(sourcePrefix) {
                    sourceSet = path.dropFirst(sourcePrefix.count).split(separator: "/").first.map(String.init)
                }
            }
            return Context(
                name: sourceSet.map { module.name + "." + $0 } ?? module.name,
                moduleDirectory: module.directory,
                sourceRoot: sourceRoot
            )
        }
    }
}
