import EditorIntelligence
import Foundation
import JavaIntelligence

struct LoadedProject {
    let fixture: URL
    let paths: JavaIndexPaths
    let roots: [URL]
    let index: JavaIndex
    let nameIndex: JavaNameIndex
    let roleIndex: JavaRoleIndex
    let sourceEvents: [String]
    let nameEvents: [String]
    let sourceMilliseconds: Int
    let nameMilliseconds: Int
    let shardClasses: Int

    func candidates() -> JavaIndexedOrScanningCandidates {
        JavaIndexedOrScanningCandidates(nameIndex: nameIndex, roleIndex: roleIndex)
    }

    func environment() -> JavaReferenceEnvironment {
        JavaReferenceEnvironment(index: index, cacheRoot: paths.root, indexPaths: paths)
    }
}

func describe(_ event: JavaIndexScheduler.Progress) -> String {
    switch event {
    case .rootStarted(let id): return "started \(URL(fileURLWithPath: id).lastPathComponent)"
    case .rootSkipped(let id, let reason): return "skipped \(URL(fileURLWithPath: id).lastPathComponent) \(reason)"
    case .rootFinished(let id, let count): return "finished \(URL(fileURLWithPath: id).lastPathComponent) classes=\(count)"
    case .rootFailed(let id, let message): return "failed \(URL(fileURLWithPath: id).lastPathComponent) \(message)"
    case .allFinished: return "allFinished"
    }
}

/// With `includeJDK`, the JDK's own classes join the index and it is declared complete, so the rules that need a
/// closed hierarchy (`unimplemented-abstract-method`, `unresolved-*`) can answer. The scored scenarios leave it off,
/// which keeps their numbers comparable with earlier runs.
func loadProject(fixture: URL, indexRoot: URL, force: Bool, includeJDK: Bool = false) async throws -> LoadedProject {
    let paths = JavaIndexPaths(root: indexRoot)
    paths.ensureDirectoryExists()
    let roots = sourceRoots(of: fixture)
    let scheduler = JavaIndexScheduler(paths: paths)
    let pairs: [(root: any JavaIndexableRoot, shardURL: URL)] = roots.map { directory in
        (SourceRoot(directory: directory), paths.projectSourcesShard(for: directory))
    }
    let sourceStart = ContinuousClock.now
    var sourceEvents: [String] = []
    for await event in await scheduler.index(pairs, force: force) {
        sourceEvents.append(describe(event))
    }
    let sourceMilliseconds = milliseconds(ContinuousClock.now - sourceStart)

    let index = JavaIndex()
    var sources: [JavaIndex.Source] = []
    var shardClasses = 0
    for directory in roots {
        let shard = paths.projectSourcesShard(for: directory)
        let reader = try JavaIndexShardReader(url: shard)
        shardClasses += reader.allQualifiedNames.count
        sources.append(JavaIndex.Source(precedence: 1, reader: reader, shardPath: shard.path))
    }
    var classpathComplete = false
    if includeJDK, let home = javaHomePath(), let installation = JDKLocator().installation(atUserSelected: home) {
        let (root, kind) = JDKIndexRoot.make(for: installation)
        let shard = paths.jdkShard(installation, kind: kind)
        for await _ in await scheduler.index([(root, shard)], force: false) {}
        sources.append(JavaIndex.Source(precedence: 3, reader: try JavaIndexShardReader(url: shard), shardPath: shard.path))
        classpathComplete = true
    }
    let swapStart = ContinuousClock.now
    await index.setSources(sources, classpathComplete: classpathComplete)
    let swapMilliseconds = milliseconds(ContinuousClock.now - swapStart)

    let nameIndex = JavaNameIndex(paths: paths)
    let nameStart = ContinuousClock.now
    var nameEvents: [String] = []
    for await event in await nameIndex.build(roots: roots) {
        nameEvents.append(describe(event))
    }
    let nameMilliseconds = milliseconds(ContinuousClock.now - nameStart)
    let roleIndex = JavaRoleIndex(paths: paths)
    for await _ in await roleIndex.build(roots: roots) {}

    _ = swapMilliseconds
    return LoadedProject(
        fixture: fixture, paths: paths, roots: roots, index: index,
        nameIndex: nameIndex, roleIndex: roleIndex,
        sourceEvents: sourceEvents, nameEvents: nameEvents,
        sourceMilliseconds: sourceMilliseconds, nameMilliseconds: nameMilliseconds,
        shardClasses: shardClasses
    )
}

func navigationContext(_ document: Document, kind: NavigationKind) -> NavigationContext {
    NavigationContext(document: document, cursor: document.cursor, selection: document.selection, kind: kind)
}

func refactoringContext(_ document: Document) -> RefactoringContext {
    RefactoringContext(document: document, cursor: document.cursor, selection: document.selection, documentURL: document.url)
}

func prepareProviders(_ project: LoadedProject) async -> (JavaRenameProvider, JavaRefactoringProvider, JavaFindUsagesProvider, JavaGoToDefinitionProvider) {
    let rename = JavaRenameProvider(index: project.index, indexPaths: project.paths, candidates: project.candidates())
    await rename.setRoots(project.roots)
    let refactoring = JavaRefactoringProvider(index: project.index, indexPaths: project.paths, candidates: project.candidates())
    await refactoring.setRoots(project.roots)
    let usages = JavaFindUsagesProvider(index: project.index, indexPaths: project.paths, nameIndex: project.nameIndex, roleIndex: project.roleIndex)
    await usages.setProjectRoots(project.roots)
    let definition = JavaGoToDefinitionProvider(index: project.index, indexPaths: project.paths)
    return (rename, refactoring, usages, definition)
}
