import Foundation

/// The decoded output of ``GradleProjectModelScript``. Gradle resolves each source set's compile
/// classpath; Umbra keeps that split so completion in a file sees only the source set that contains
/// it (its own sources, the source sets it depends on, and the external jars on that classpath).
///
/// All `URL`s are absolute `file://` URLs (the script emits `file.toURI().toString()` so `Codable`'s
/// single-string `URL` decoding produces a proper file URL rather than a scheme-less one).
public struct JavaGradleProjectModel: Codable, Sendable, Equatable {
    public struct GradleTask: Codable, Hashable, Sendable {
        /// Fully-qualified Gradle task path, e.g. `:build`, `:app:test`.
        public let path: String
        public let name: String
        /// Gradle task group, e.g. `build`, `verification`, `application`.
        public let group: String
        public let description: String

        public init(path: String, name: String, group: String, description: String = "") {
            self.path = path
            self.name = name
            self.group = group
            self.description = description
        }
    }

    public struct ProjectDependency: Codable, Hashable, Sendable {
        public let projectPath: String
        /// Source set of the dependency project that this edge compiles against. `main` for a normal
        /// `project(":lib")`; `testFixtures` when the resolved variant is a test-fixtures variant.
        public let sourceSetName: String

        public init(projectPath: String, sourceSetName: String) {
            self.projectPath = projectPath
            self.sourceSetName = sourceSetName
        }
    }

    public struct SourceSet: Codable, Sendable, Equatable {
        public let name: String
        public let sourceDirs: [URL]
        /// Where this source set's compiled classes and processed resources go
        /// (`build/classes/java/main`, `build/resources/main`, …). Part of the run classpath.
        public let outputDirs: [URL]
        /// Jars on this source set's compile classpath (`compileClasspath`, `testCompileClasspath`,
        /// `integrationTestCompileClasspath`, …). Does not include project dependencies or
        /// `runtimeOnly` artifacts.
        public let compileClasspathJars: [URL]
        public let projectDependencies: [ProjectDependency]
        /// Jars on this source set's runtime classpath (`runtimeClasspath`, `testRuntimeClasspath`, …):
        /// `implementation` and `runtimeOnly` artifacts, transitively. Empty when the model was
        /// synced before runtime classpaths were recorded (format version 3 and older).
        public let runtimeClasspathJars: [URL]
        /// Projects on the runtime classpath, transitive ones included.
        public let runtimeProjectDependencies: [ProjectDependency]
        /// Where annotation processors write sources for this source set (the compile task's
        /// `generatedSourceOutputDirectory`, e.g. `build/generated/sources/annotationProcessor/java/main`).
        /// Empty for a model synced before format version 5. The directories may not exist yet.
        public let generatedSourceDirs: [URL]
        /// Jars on the source set's `annotationProcessor` configuration (Lombok, MapStruct, …).
        public let annotationProcessorJars: [URL]
        /// Projects on the `annotationProcessor` configuration. Their output folders belong on the processor path.
        /// Empty for a model synced before format version 11.
        public let annotationProcessorProjects: [ProjectDependency]
        /// The compile task's `-A` processor options and `--enable-preview`, which change what `javac` reports.
        /// Empty for a model synced before format version 11.
        public let compilerOptions: [String]
        /// Pattern filters the source set's `SourceDirectorySet` applies (`sourceSets.main.java.exclude`)
        /// as relative Ant-style paths. A file the build excludes from compilation is not checked or
        /// indexed. Empty for a model synced before format version 12.
        public let sourceExcludes: [String]
        /// Module roots the project's `JavaCompile` passes via `--add-modules` (e.g.
        /// `jdk.incubator.vector`). `--add-modules` is the one compile-time module flag that
        /// composes with `--release`; `--add-exports` is rejected alongside it and
        /// `--add-opens`/`--add-reads` are runtime-only, so only `--add-modules` is captured.
        /// Empty for a model synced before format version 7.
        public let addModules: [String]
        /// How this source set's compile task is configured (`--release`, toolchain, source and
        /// target compatibility). `nil` for a model synced before format version 9: unknown, so
        /// no platform API restriction is assumed (``JavaPlatformAPI/legacy(languageLevel:)``).
        public let compiler: JavaCompilerSettings?

        public init(
            name: String,
            sourceDirs: [URL] = [],
            outputDirs: [URL] = [],
            compileClasspathJars: [URL] = [],
            projectDependencies: [ProjectDependency] = [],
            runtimeClasspathJars: [URL] = [],
            runtimeProjectDependencies: [ProjectDependency] = [],
            generatedSourceDirs: [URL] = [],
            annotationProcessorJars: [URL] = [],
            annotationProcessorProjects: [ProjectDependency] = [],
            compilerOptions: [String] = [],
            sourceExcludes: [String] = [],
            addModules: [String] = [],
            compiler: JavaCompilerSettings? = nil
        ) {
            self.compiler = compiler
            self.name = name
            self.sourceDirs = sourceDirs
            self.outputDirs = outputDirs
            self.compileClasspathJars = compileClasspathJars
            self.projectDependencies = projectDependencies
            self.runtimeClasspathJars = runtimeClasspathJars
            self.runtimeProjectDependencies = runtimeProjectDependencies
            self.generatedSourceDirs = generatedSourceDirs
            self.annotationProcessorJars = annotationProcessorJars
            self.annotationProcessorProjects = annotationProcessorProjects
            self.compilerOptions = compilerOptions
            self.sourceExcludes = sourceExcludes
            self.addModules = addModules
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            name = try container.decode(String.self, forKey: .name)
            sourceDirs = try container.decodeIfPresent([URL].self, forKey: .sourceDirs) ?? []
            outputDirs = try container.decodeIfPresent([URL].self, forKey: .outputDirs) ?? []
            compileClasspathJars = try container.decodeIfPresent([URL].self, forKey: .compileClasspathJars) ?? []
            projectDependencies = try container.decodeIfPresent([ProjectDependency].self, forKey: .projectDependencies) ?? []
            runtimeClasspathJars = try container.decodeIfPresent([URL].self, forKey: .runtimeClasspathJars) ?? []
            runtimeProjectDependencies = try container.decodeIfPresent([ProjectDependency].self, forKey: .runtimeProjectDependencies) ?? []
            generatedSourceDirs = try container.decodeIfPresent([URL].self, forKey: .generatedSourceDirs) ?? []
            annotationProcessorJars = try container.decodeIfPresent([URL].self, forKey: .annotationProcessorJars) ?? []
            annotationProcessorProjects =
                try container.decodeIfPresent([ProjectDependency].self, forKey: .annotationProcessorProjects) ?? []
            compilerOptions = try container.decodeIfPresent([String].self, forKey: .compilerOptions) ?? []
            sourceExcludes = try container.decodeIfPresent([String].self, forKey: .sourceExcludes) ?? []
            addModules = try container.decodeIfPresent([String].self, forKey: .addModules) ?? []
            compiler = try container.decodeIfPresent(JavaCompilerSettings.self, forKey: .compiler)
        }
    }

    /// A Gradle `Test` task (format version 6 and newer).
    public struct GradleTestTask: Codable, Hashable, Sendable {
        /// Fully-qualified task path, e.g. `:app:test`, `:app:integrationTest`.
        public let path: String
        public let name: String
        /// The source set whose classes the task runs (matched by `testClassesDirs`), when known.
        public let sourceSetName: String?
        /// Directory the task's JUnit XML reports (`TEST-*.xml`) are written to.
        public let resultsDir: URL?

        public init(path: String, name: String, sourceSetName: String? = nil, resultsDir: URL? = nil) {
            self.path = path
            self.name = name
            self.sourceSetName = sourceSetName
            self.resultsDir = resultsDir
        }
    }

    public struct Subproject: Codable, Sendable, Equatable {
        /// Gradle project path, e.g. `:`, `:app`, `:lib:core`.
        public let path: String
        public let directory: URL
        /// `nil` for a project with no Java plugin applied (a pure aggregator) or where neither a
        /// toolchain nor `sourceCompatibility` could be read.
        public let languageLevel: Int?
        public let sourceSets: [SourceSet]
        public let tasks: [GradleTask]
        /// The project's `Test` tasks. Empty for a model synced before format version 6.
        public let testTasks: [GradleTestTask]
        /// The effective main class of the project's `run` task, or `nil` when there is no `run`
        /// task or it names none (running it fails with "No main class specified"). `nil` for a
        /// model synced before format version 8.
        public let runMainClass: String?

        public init(
            path: String,
            directory: URL,
            languageLevel: Int? = nil,
            sourceSets: [SourceSet] = [],
            tasks: [GradleTask] = [],
            testTasks: [GradleTestTask] = [],
            runMainClass: String? = nil
        ) {
            self.path = path
            self.directory = directory
            self.languageLevel = languageLevel
            self.sourceSets = sourceSets
            self.tasks = tasks
            self.testTasks = testTasks
            self.runMainClass = runMainClass
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            path = try container.decode(String.self, forKey: .path)
            directory = try container.decode(URL.self, forKey: .directory)
            languageLevel = try container.decodeIfPresent(Int.self, forKey: .languageLevel)
            sourceSets = try container.decodeIfPresent([SourceSet].self, forKey: .sourceSets) ?? []
            tasks = try container.decodeIfPresent([GradleTask].self, forKey: .tasks) ?? []
            testTasks = try container.decodeIfPresent([GradleTestTask].self, forKey: .testTasks) ?? []
            runMainClass = try container.decodeIfPresent(String.self, forKey: .runMainClass)
        }

        /// Convenience for tests that still think in main/test directories and jars. Builds a `main`
        /// source set and, when any test input is present, a `test` source set that depends on `main`.
        /// `sourceDirs` is required (no default) so a bare `(path, directory)` still resolves to the
        /// primary init instead of going ambiguous.
        public init(
            path: String,
            directory: URL,
            sourceDirs: [URL],
            testSourceDirs: [URL] = [],
            languageLevel: Int? = nil,
            compileClasspathJars: [URL] = [],
            testClasspathJars: [URL] = []
        ) {
            var sets: [SourceSet] = []
            if !sourceDirs.isEmpty || !compileClasspathJars.isEmpty {
                sets.append(SourceSet(name: "main", sourceDirs: sourceDirs, compileClasspathJars: compileClasspathJars))
            }
            if !testSourceDirs.isEmpty || !testClasspathJars.isEmpty {
                sets.append(SourceSet(
                    name: "test",
                    sourceDirs: testSourceDirs,
                    compileClasspathJars: testClasspathJars,
                    projectDependencies: [ProjectDependency(projectPath: path, sourceSetName: "main")]
                ))
            }
            self.init(path: path, directory: directory, languageLevel: languageLevel, sourceSets: sets)
        }

        /// Directories of the `main` source set. Kept so callers that only need production sources
        /// don't have to walk `sourceSets` themselves.
        public var sourceDirs: [URL] {
            sourceSets.first { $0.name == "main" }?.sourceDirs ?? []
        }

        public var testSourceDirs: [URL] {
            sourceSets.first { $0.name == "test" }?.sourceDirs ?? []
        }

        public var compileClasspathJars: [URL] {
            sourceSets.first { $0.name == "main" }?.compileClasspathJars ?? []
        }

        public var testClasspathJars: [URL] {
            sourceSets.first { $0.name == "test" }?.compileClasspathJars ?? []
        }

        /// This module's own tasks, grouped and ordered like ``JavaGradleProjectModel/taskGroups``.
        public var taskGroups: [TaskGroup] {
            JavaGradleProjectModel.groupTasks(tasks)
        }
    }

    public let formatVersion: Int
    public let gradleVersion: String
    public let subprojects: [Subproject]
    /// Human-readable descriptions of dependencies that failed to resolve, collected across every
    /// subproject and source set. `lenient(true)` resolution means one bad dependency degrades
    /// gracefully instead of failing the whole sync.
    public let unresolved: [String]

    public init(formatVersion: Int, gradleVersion: String, subprojects: [Subproject], unresolved: [String] = []) {
        self.formatVersion = formatVersion
        self.gradleVersion = gradleVersion
        self.subprojects = subprojects
        self.unresolved = unresolved
    }
}

extension JavaGradleProjectModel {
    public struct TaskGroup: Sendable {
        public let name: String
        public let tasks: [GradleTask]

        public var displayName: String { name.isEmpty ? "other" : name }
    }

    /// The source set whose directory is the longest prefix of `file`, or `nil` when the file is
    /// outside every source set (unsaved buffers, scripts at the project root).
    public func sourceSet(containing file: URL) -> (subproject: Subproject, sourceSet: SourceSet)? {
        let path = file.standardizedFileURL.path
        var bestLength = -1
        var best: (Subproject, SourceSet)?
        for subproject in subprojects {
            for sourceSet in subproject.sourceSets {
                for directory in sourceSet.sourceDirs {
                    let dirPath = Self.directoryPath(directory)
                    guard path == dirPath || path.hasPrefix(dirPath + "/") else { continue }
                    guard dirPath.count > bestLength else { continue }
                    bestLength = dirPath.count
                    best = (subproject, sourceSet)
                }
            }
        }
        return best
    }

    /// Whether the build excludes `file` from `sourceSet`'s compilation. Patterns are relative to
    /// the source directory that contains the file, as Gradle's `SourceDirectorySet.exclude` declares
    /// them (`io/.../Excluded.java`, `**/*Generated.java`, …).
    public static func isSourceFileExcluded(_ file: URL, in sourceSet: SourceSet) -> Bool {
        guard !sourceSet.sourceExcludes.isEmpty else { return false }
        let path = file.standardizedFileURL.path
        for directory in sourceSet.sourceDirs {
            let dirPath = directoryPath(directory)
            guard path.hasPrefix(dirPath + "/") else { continue }
            let relative = String(path.dropFirst(dirPath.count + 1))
            if sourceSet.sourceExcludes.contains(where: { matches(pattern: $0, path: relative) }) { return true }
        }
        return false
    }

    /// Whether the build excludes `file` from the source set that owns it.
    public func isSourceFileExcluded(_ file: URL) -> Bool {
        guard let match = sourceSet(containing: file) else { return false }
        return Self.isSourceFileExcluded(file, in: match.sourceSet)
    }

    /// The exclude patterns common to every source set using `directory`, so `SourceRoot` leaves
    /// out exactly the files none of them compile.
    public func sourceExcludes(forDirectory directory: URL) -> [String] {
        let path = Self.directoryPath(directory)
        var lists: [Set<String>] = []
        for subproject in subprojects {
            for sourceSet in subproject.sourceSets where sourceSet.sourceDirs.contains(where: { Self.directoryPath($0) == path }) {
                lists.append(Set(sourceSet.sourceExcludes))
            }
        }
        guard var common = lists.first else { return [] }
        for list in lists.dropFirst() { common.formIntersection(list) }
        return common.sorted()
    }

    /// Ant-style pattern matching for source excludes (`**`, `*`, `?`, literal text).
    public static func matches(pattern: String, path: String) -> Bool {
        var pattern = pattern.replacingOccurrences(of: "\\", with: "/")
        while pattern.hasPrefix("/") { pattern.removeFirst() }
        if pattern.hasPrefix("./") { pattern.removeFirst(2) }
        var regex = "^"
        var index = pattern.startIndex
        while index < pattern.endIndex {
            if pattern[index...].hasPrefix("**/") {
                regex += "(?:.*/)?"
                index = pattern.index(index, offsetBy: 3)
            } else if pattern[index...].hasPrefix("**") {
                regex += ".*"
                index = pattern.index(index, offsetBy: 2)
            } else {
                let character = pattern[index]
                if character == "*" { regex += "[^/]*" }
                else if character == "?" { regex += "[^/]" }
                else if ".+()^$|[]{}\\".contains(character) { regex += "\\\(character)" }
                else { regex.append(character) }
                index = pattern.index(after: index)
            }
        }
        regex += "$"
        return path.range(of: regex, options: .regularExpression) != nil
    }

    /// The language level of the module `file` belongs to: its source set's subproject, else the
    /// subproject whose directory is the longest prefix. `nil` when none declares one.
    public func languageLevel(forFile file: URL) -> Int? {
        if let level = sourceSet(containing: file)?.subproject.languageLevel { return level }
        let path = file.standardizedFileURL.path
        return subprojects
            .filter { path.hasPrefix(Self.directoryPath($0.directory) + "/") }
            .max { Self.directoryPath($0.directory).count < Self.directoryPath($1.directory).count }?
            .languageLevel
    }

    /// The platform API `file`'s source set compiles against (``JavaPlatformAPI``), or `nil` when
    /// the file is outside every source set.
    public func platformAPI(forFile file: URL) -> JavaPlatformAPI? {
        guard let match = sourceSet(containing: file) else { return nil }
        return Self.platformAPI(subproject: match.subproject, sourceSet: match.sourceSet)
    }

    public static func platformAPI(subproject: Subproject, sourceSet: SourceSet) -> JavaPlatformAPI {
        JavaPlatformAPI(settings: sourceSet.compiler, legacyLanguageLevel: subproject.languageLevel)
    }

    /// Every API release some source set resolves against (``JavaPlatformAPI/apiRelease``): the
    /// platforms the host indexes besides the selected JDK's own.
    public var platformReleases: Set<Int> {
        var releases = Set<Int>()
        for subproject in subprojects {
            for sourceSet in subproject.sourceSets {
                if let release = Self.platformAPI(subproject: subproject, sourceSet: sourceSet).apiRelease {
                    releases.insert(release)
                }
            }
        }
        return releases
    }

    /// What a program in `file`'s source set runs with, first entry first: the source set's own
    /// output directories, then those of every project on its runtime classpath, then the resolved
    /// runtime jars. Dependencies come after the code that uses them, as `java -cp` expects.
    ///
    /// A source set other than `main` also gets its project's `main` output, which Gradle puts on
    /// the `test` classpath as a file collection rather than a project dependency. Directories
    /// that don't exist yet (nothing built) are still listed, since a build creates them.
    /// `nil` when `file` is not in any source set. A model synced before runtime classpaths were
    /// recorded has no runtime jars, so the result is only the output directories.
    public func runtimeClasspath(forFile file: URL) -> [URL]? {
        guard let match = sourceSet(containing: file) else { return nil }
        var entries: [URL] = []
        var seen = Set<String>()
        func add(_ urls: [URL]) {
            for url in urls where seen.insert(url.standardizedFileURL.path).inserted {
                entries.append(url.standardizedFileURL)
            }
        }
        add(match.sourceSet.outputDirs)
        if match.sourceSet.name != "main",
           let main = match.subproject.sourceSets.first(where: { $0.name == "main" }) {
            add(main.outputDirs)
        }
        for dependency in match.sourceSet.runtimeProjectDependencies {
            guard let target = subprojects.first(where: { $0.path == dependency.projectPath }) else { continue }
            let set = target.sourceSets.first { $0.name == dependency.sourceSetName }
                ?? target.sourceSets.first { $0.name == "main" }
            if let set { add(set.outputDirs) }
        }
        add(match.sourceSet.runtimeClasspathJars)
        return entries
    }

    /// Shard paths a completion in `file` may see: this source set's directories and compile jars,
    /// plus the directories of each project dependency's source set (`main` if the named set is
    /// missing). `nil` when `file` is not in any source set, which means "do not scope".
    ///
    /// Paths match ``sourceIndexTargets(paths:)`` / ``jarIndexTargets(paths:)`` so they line up with
    /// the `shardPath` stored on each ``JavaIndex/Source``.
    public func visibleShardPaths(forFile file: URL, paths: JavaIndexPaths) -> Set<String>? {
        guard let match = sourceSet(containing: file) else { return nil }
        var shards = Set<String>()
        // The platform the source set compiles against, when the build restricts it.
        if let release = Self.platformAPI(subproject: match.subproject, sourceSet: match.sourceSet).apiRelease {
            shards.insert(JavaPlatformScope.token(release: release))
        }
        addSourceDirShards(match.sourceSet.sourceDirs + match.sourceSet.generatedSourceDirs, to: &shards, paths: paths)
        for jar in match.sourceSet.compileClasspathJars {
            shards.insert(paths.jarShard(jar).path)
        }
        for dependency in match.sourceSet.projectDependencies {
            guard let target = subprojects.first(where: { $0.path == dependency.projectPath }) else { continue }
            let set = target.sourceSets.first { $0.name == dependency.sourceSetName }
                ?? target.sourceSets.first { $0.name == "main" }
            if let set {
                addSourceDirShards(set.sourceDirs + set.generatedSourceDirs, to: &shards, paths: paths)
            }
        }
        return shards
    }

    /// The inverse of ``visibleShardPaths(forFile:paths:)``: every source set that can see the
    /// shard at `shardPath` (its own directories, or a dependency's), the shard's own set included.
    /// A symbol declared in that shard can only be referenced from these source sets.
    public func sourceSets(seeing shardPath: String, paths: JavaIndexPaths) -> [(subproject: Subproject, sourceSet: SourceSet)] {
        var result: [(subproject: Subproject, sourceSet: SourceSet)] = []
        for subproject in subprojects {
            for sourceSet in subproject.sourceSets {
                var shards = Set<String>()
                addSourceDirShards(sourceSet.sourceDirs + sourceSet.generatedSourceDirs, to: &shards, paths: paths)
                for jar in sourceSet.compileClasspathJars { shards.insert(paths.jarShard(jar).path) }
                for dependency in sourceSet.projectDependencies {
                    guard let target = subprojects.first(where: { $0.path == dependency.projectPath }) else { continue }
                    let set = target.sourceSets.first { $0.name == dependency.sourceSetName }
                        ?? target.sourceSets.first { $0.name == "main" }
                    if let set { addSourceDirShards(set.sourceDirs + set.generatedSourceDirs, to: &shards, paths: paths) }
                }
                if shards.contains(shardPath) { result.append((subproject, sourceSet)) }
            }
        }
        return result
    }

    /// Gradle task path for a source set, e.g. `:test` or `:app:integrationTest`.
    public func gradleTaskPath(subproject: Subproject, sourceSet: SourceSet) -> String {
        subproject.path == ":" ? ":\(sourceSet.name)" : "\(subproject.path):\(sourceSet.name)"
    }

    /// Gradle verification task for tests in `file`, or `nil` when the file is not in a source set.
    public func gradleTaskPath(forFile file: URL) -> String? {
        guard let match = sourceSet(containing: file) else { return nil }
        return gradleTaskPath(subproject: match.subproject, sourceSet: match.sourceSet)
    }

    /// Every non-`main` source set directory that exists on disk (typically `src/test/java`, …).
    public var existingTestSourceDirectories: [URL] {
        var all: [URL] = []
        var seen = Set<URL>()
        for subproject in subprojects {
            for sourceSet in subproject.sourceSets where sourceSet.name != "main" {
                for directory in sourceSet.sourceDirs {
                    let standardized = directory.standardizedFileURL
                    guard FileManager.default.fileExists(atPath: standardized.path) else { continue }
                    guard seen.insert(standardized).inserted else { continue }
                    all.append(standardized)
                }
            }
        }
        return all.sorted { $0.path.count < $1.path.count }
    }

    /// Every source set's directories that actually exist on disk, deduplicated, with any directory
    /// nested inside another one already kept dropped -- overlapping `SourceRoot`s would otherwise
    /// walk (and index) the same `.java` files twice.
    public var existingSourceDirectories: [URL] {
        var all: [URL] = []
        var seen = Set<URL>()
        for subproject in subprojects {
            for sourceSet in subproject.sourceSets {
                for directory in sourceSet.sourceDirs {
                    let standardized = directory.standardizedFileURL
                    guard FileManager.default.fileExists(atPath: standardized.path) else { continue }
                    guard seen.insert(standardized).inserted else { continue }
                    all.append(standardized)
                }
            }
        }
        let byLength = all.sorted { $0.path.count < $1.path.count }
        var kept: [URL] = []
        for candidate in byLength {
            let candidatePrefix = candidate.path.hasSuffix("/") ? candidate.path : candidate.path + "/"
            let isNested = kept.contains { existing in
                let existingPrefix = existing.path.hasSuffix("/") ? existing.path : existing.path + "/"
                return candidatePrefix.hasPrefix(existingPrefix)
            }
            guard !isNested else { continue }
            kept.append(candidate)
        }
        return kept
    }

    /// User-visible Gradle tasks from every subproject, grouped and sorted for IDE presentation.
    public var taskGroups: [TaskGroup] {
        Self.groupTasks(subprojects.flatMap(\.tasks))
    }

    /// Groups `tasks` by Gradle group, sorting groups and tasks alphabetically by display name.
    public static func groupTasks(_ tasks: [GradleTask]) -> [TaskGroup] {
        var grouped: [String: [GradleTask]] = [:]
        for task in tasks {
            grouped[task.group, default: []].append(task)
        }
        return grouped.map { name, tasks in
            let sortedTasks = tasks.sorted { lhs, rhs in
                let order = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
                return order == .orderedSame ? lhs.path < rhs.path : order == .orderedAscending
            }
            return TaskGroup(name: name, tasks: sortedTasks)
        }.sorted { lhs, rhs in
            let order = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
            return order == .orderedSame ? lhs.name < rhs.name : order == .orderedAscending
        }
    }

    /// Every resolved jar across every source set, deduplicated -- shared dependencies between
    /// modules shouldn't be indexed twice. Visibility is a query-time concern, not an indexing one.
    public var classpathJars: [URL] {
        var set = Set<URL>()
        for subproject in subprojects {
            for sourceSet in subproject.sourceSets {
                set.formUnion(sourceSet.compileClasspathJars)
            }
        }
        return set.sorted { $0.path < $1.path }
    }

    /// The highest declared language level across every subproject, used to pick a JDK
    /// (`JDKLocator.select(minimumFeatureVersion:)`) and to let jar roots favor the newest
    /// applicable entry in a multi-release jar.
    public var maxLanguageLevel: Int? {
        // A `--release N` needs a JDK of at least N as much as a toolchain or source level does.
        (subprojects.compactMap(\.languageLevel) + Array(platformReleases)).max()
    }

    /// One ``SourceRoot`` per existing source directory, paired with the shard URL
    /// ``JavaIndexScheduler`` should write it to.
    public func sourceIndexTargets(paths: JavaIndexPaths) -> [(root: any JavaIndexableRoot, shardURL: URL)] {
        let regular = existingSourceDirectories
        let generated = existingGeneratedSourceDirectories.filter { candidate in
            !regular.contains { candidate.path == $0.path || candidate.path.hasPrefix($0.path + "/") }
        }
        return regular.map { directory in
            (SourceRoot(directory: directory, excludes: sourceExcludes(forDirectory: directory)) as any JavaIndexableRoot,
             paths.projectSourcesShard(for: directory))
        } + generated.map { directory in
            (SourceRoot(directory: directory, isGenerated: true) as any JavaIndexableRoot, paths.projectSourcesShard(for: directory))
        }
    }

    /// Every annotation-processor output directory the model declares, whether or not it exists
    /// yet: a first build creates them, and a clean removes them.
    public var declaredGeneratedSourceDirectories: [URL] {
        var seen = Set<URL>()
        var result: [URL] = []
        for subproject in subprojects {
            for sourceSet in subproject.sourceSets {
                for directory in sourceSet.generatedSourceDirs {
                    let standardized = directory.standardizedFileURL
                    if seen.insert(standardized).inserted { result.append(standardized) }
                }
            }
        }
        return result
    }

    /// Whether any of `changed` (paths from the file watcher) can alter what the generated roots
    /// hold: a `.java` file or a directory inside one, the directory itself, or a parent of it
    /// (`build/` appearing after a first build, vanishing on a clean). Other files are noise.
    public func affectsGeneratedSources(_ changed: [URL]) -> Bool {
        let roots = declaredGeneratedSourceDirectories.map(\.path)
        guard !roots.isEmpty else { return false }
        for url in changed {
            // The watcher's paths are already absolute and normalized; `standardizedFileURL` costs
            // ~6 µs a path, which adds up to tens of milliseconds on the main actor for a checkout.
            let raw = url.path
            let needsStandardizing = raw.contains("/./") || raw.contains("/../")
                || raw.hasSuffix("/.") || raw.hasSuffix("/..") || raw.hasPrefix("/private/")
            let path = needsStandardizing ? url.standardizedFileURL.path : raw
            for root in roots {
                if path == root || root.hasPrefix(path + "/") { return true }
                if path.hasPrefix(root + "/"), url.pathExtension == "java" || url.pathExtension.isEmpty { return true }
            }
        }
        return false
    }

    /// Annotation-processor output directories that exist on disk, deduplicated.
    public var existingGeneratedSourceDirectories: [URL] {
        var seen = Set<URL>()
        var result: [URL] = []
        for subproject in subprojects {
            for sourceSet in subproject.sourceSets {
                for directory in sourceSet.generatedSourceDirs {
                    let standardized = directory.standardizedFileURL
                    guard FileManager.default.fileExists(atPath: standardized.path),
                          seen.insert(standardized).inserted else { continue }
                    result.append(standardized)
                }
            }
        }
        return result
    }

    /// One ``JarRoot`` per unique resolved jar, paired with its shard URL.
    public func jarIndexTargets(paths: JavaIndexPaths) -> [(root: any JavaIndexableRoot, shardURL: URL)] {
        classpathJars.map { jarURL in
            (JarRoot(jarURL: jarURL, languageLevel: maxLanguageLevel ?? Int.max), paths.jarShard(jarURL))
        }
    }

    private func addSourceDirShards(_ directories: [URL], to shards: inout Set<String>, paths: JavaIndexPaths) {
        for directory in directories {
            let standardized = directory.standardizedFileURL
            guard FileManager.default.fileExists(atPath: standardized.path) else { continue }
            shards.insert(paths.projectSourcesShard(for: standardized).path)
        }
    }

    private static func directoryPath(_ directory: URL) -> String {
        let path = directory.standardizedFileURL.path
        return path.hasSuffix("/") ? String(path.dropLast()) : path
    }
}
