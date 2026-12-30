import Foundation

/// What kind of project a file belongs to, which decides its classpath and source path.
public enum JavacProjectKind: Sendable {
    /// A folder with no build tool: no classpath, and the source path is the package root inferred
    /// from the file's `package` declaration.
    case plainFolder
    /// A synced Gradle project: the file's source set gives the classpath and source path.
    case gradle(JavaGradleProjectModel)
}

/// A fully-built `javac` command for one file, plus where the caller must write the buffer text.
public struct JavacInvocation: Sendable {
    public let executable: URL
    public let arguments: [String]
    public let environment: [String: String]
    /// The file `javac` is told to compile. It holds the editor's (possibly unsaved) text, so the
    /// caller writes the buffer here before launching, and messages about this path belong to the
    /// original file.
    public let bufferFile: URL
}

/// Builds `javac` command lines that check one file against a project's classpath, without
/// producing usable output. The annotation processors the project model resolved (Lombok,
/// MapStruct, Dagger, …) run on `-processorpath`, so their generated members resolve instead of
/// erroring; with none resolved, `-proc:none` keeps them off.
/// The project's classpath truth for one file, shared by the cold CLI `javac` invocation and
/// the warm analysis-server module: same jars, same source path, same language level.
public struct JavacResolvedSettings: Sendable, Equatable {
    /// Stable server module id (`"plain"`, or the Gradle subproject plus source-set name).
    public let moduleId: String
    public let classpath: [URL]
    public let sourcepath: [URL]
    public let processorJars: [URL]
    public let languageLevel: Int?
    public let packageName: String?
    /// `--add-modules` roots from the source set's `JavaCompile` (e.g. `jdk.incubator.vector`).
    public let addModules: [String]
    /// The platform API the build compiles against; decides `--release` versus `-source`.
    public let platform: JavaPlatformAPI
    /// `-A` processor options and `--enable-preview`, as the build passes them.
    public let compilerOptions: [String]

    public init(
        moduleId: String, classpath: [URL], sourcepath: [URL], processorJars: [URL], languageLevel: Int?,
        packageName: String?, addModules: [String] = [], platform: JavaPlatformAPI? = nil, compilerOptions: [String] = []
    ) {
        self.compilerOptions = compilerOptions
        self.platform = platform ?? .legacy(languageLevel: languageLevel)
        self.moduleId = moduleId
        self.classpath = classpath
        self.sourcepath = sourcepath
        self.processorJars = processorJars
        self.languageLevel = languageLevel
        self.packageName = packageName
        self.addModules = addModules
    }
}

public enum JavacInvocationBuilder {
    /// - Returns: `nil` when the file can't be checked meaningfully: a Gradle file outside every
    ///   source set (compiling it would only produce noise).
    public static func resolve(file: URL, text: String, kind: JavacProjectKind) -> JavacResolvedSettings? {
        let packageName = packageDeclaration(in: text)
        switch kind {
        case .plainFolder:
            let root = sourceRoot(for: file, packageName: packageName)
            return JavacResolvedSettings(
                moduleId: "plain:\(root.path)", classpath: [], sourcepath: [root],
                processorJars: [], languageLevel: nil, packageName: packageName
            )
        case .gradle(let model):
            guard let match = model.sourceSet(containing: file),
                  !JavaGradleProjectModel.isSourceFileExcluded(file, in: match.sourceSet) else { return nil }
            var sourcepath = match.sourceSet.sourceDirs + match.sourceSet.generatedSourceDirs
            // Test (and other) source sets see their module's main classes.
            if match.sourceSet.name != "main",
               let main = match.subproject.sourceSets.first(where: { $0.name == "main" }) {
                sourcepath += main.sourceDirs + main.generatedSourceDirs
            }
            for dependency in match.sourceSet.projectDependencies {
                guard let target = model.subprojects.first(where: { $0.path == dependency.projectPath }) else { continue }
                let set = target.sourceSets.first { $0.name == dependency.sourceSetName }
                    ?? target.sourceSets.first { $0.name == "main" }
                if let set { sourcepath += set.sourceDirs + set.generatedSourceDirs }
            }
            let outputs = projectOutputs(for: match.subproject, sourceSet: match.sourceSet, in: model)
            return JavacResolvedSettings(
                moduleId: "\(match.subproject.path):\(match.sourceSet.name)",
                classpath: match.sourceSet.compileClasspathJars + outputs, sourcepath: sourcepath,
                processorJars: match.sourceSet.annotationProcessorJars + processorOutputs(of: match.sourceSet, in: model),
                languageLevel: match.subproject.languageLevel, packageName: packageName,
                addModules: match.sourceSet.addModules,
                platform: JavaGradleProjectModel.platformAPI(subproject: match.subproject, sourceSet: match.sourceSet),
                compilerOptions: match.sourceSet.compilerOptions
            )
        }
    }

    /// The compiled outputs of the project dependencies (and the module's own main output for a
    /// test source set). Gradle puts these on the compile classpath as file collections rather than
    /// jars, so the model records them separately; without them a file that refers to a class whose
    /// source is not on the source path (or is generated) does not resolve. Transitive project
    /// dependencies are followed once each.
    private static func projectOutputs(
        for subproject: JavaGradleProjectModel.Subproject, sourceSet: JavaGradleProjectModel.SourceSet,
        in model: JavaGradleProjectModel
    ) -> [URL] {
        var outputs: [URL] = []
        var seen = Set<String>()
        func add(_ urls: [URL]) {
            for url in urls where seen.insert(url.standardizedFileURL.path).inserted {
                outputs.append(url)
            }
        }
        if sourceSet.name != "main",
           let main = subproject.sourceSets.first(where: { $0.name == "main" }) {
            add(main.outputDirs)
        }
        var queue = sourceSet.projectDependencies
        while !queue.isEmpty {
            let dependency = queue.removeFirst()
            guard let target = model.subprojects.first(where: { $0.path == dependency.projectPath }) else { continue }
            let set = target.sourceSets.first { $0.name == dependency.sourceSetName }
                ?? target.sourceSets.first { $0.name == "main" }
            guard let set else { continue }
            add(set.outputDirs)
            queue.append(contentsOf: set.projectDependencies)
        }
        return outputs
    }

    /// Where the source set's processor projects compile to. Their dependencies are already among the jars.
    private static func processorOutputs(
        of sourceSet: JavaGradleProjectModel.SourceSet, in model: JavaGradleProjectModel
    ) -> [URL] {
        sourceSet.annotationProcessorProjects.flatMap { dependency -> [URL] in
            let target = model.subprojects.first { $0.path == dependency.projectPath }
            let set = target?.sourceSets.first { $0.name == dependency.sourceSetName }
            return set?.outputDirs ?? []
        }
    }

    /// The platform flags and options javac gets, or nil when the build uses preview features of a JDK other than
    /// `jdk`: preview code compiles only with the compiling JDK's own language level named.
    private static func compileFlags(
        _ settings: JavacResolvedSettings, jdk: JDKInstallation
    ) -> (release: Int?, options: [String])? {
        var flags = platformFlags(settings.platform, jdkFeatureVersion: jdk.featureVersion)
        if settings.compilerOptions.contains("--enable-preview") {
            let source = flags.options.firstIndex(of: "-source").flatMap { flags.options.indices.contains($0 + 1) ? flags.options[$0 + 1] : nil }
            if let release = flags.release, release != jdk.featureVersion {
                return nil
            }
            if let source, Int(source) != jdk.featureVersion {
                return nil
            }
            if flags.release == nil, source == nil {
                flags.release = jdk.featureVersion
            }
        }
        return (flags.release, flags.options + settings.compilerOptions)
    }

    /// The analysis-server module for a file: the resolved jars and dirs, `--release` capped at
    /// the JDK like the CLI path, and every processor the project model resolved on the
    /// processor path (MapStruct/Dagger included, not just Lombok).
    /// `nil` under the same conditions as ``build(file:text:kind:jdk:workDirectory:)``.
    ///
    /// The server is shared by every window on the same JDK, so the module id carries `projectRoot`: two
    /// projects' `::main` must not replace each other's configuration.
    public static func serverModule(
        file: URL, text: String, kind: JavacProjectKind, jdk: JDKInstallation, projectRoot: URL? = nil
    ) -> JavaAnalysisServerModule? {
        guard let settings = resolve(file: file, text: text, kind: kind),
              let flags = compileFlags(settings, jdk: jdk) else { return nil }
        let classpath = unique(settings.classpath)
        let processorPath = resolvedProcessorJars(settings: settings, classpath: classpath)
        return JavaAnalysisServerModule(
            moduleId: projectRoot.map { "\($0.standardizedFileURL.path)|\(settings.moduleId)" } ?? settings.moduleId,
            classpath: classpath, sourcepath: unique(settings.sourcepath),
            release: flags.release,
            processorPath: processorPath, options: flags.options + addModulesOptions(settings.addModules)
        )
    }

    /// - Returns: `nil` when the file can't be checked meaningfully: the JDK has no `javac`, or a
    ///   Gradle file lies outside every source set (so compiling it would only produce noise).
    public static func build(
        file: URL,
        text: String,
        kind: JavacProjectKind,
        jdk: JDKInstallation,
        workDirectory: URL
    ) -> JavacInvocation? {
        guard let javac = jdk.javac else { return nil }
        guard let settings = resolve(file: file, text: text, kind: kind),
              let flags = compileFlags(settings, jdk: jdk) else { return nil }

        let packagePath = settings.packageName?.replacingOccurrences(of: ".", with: "/") ?? ""
        let bufferFile = workDirectory
            .appendingPathComponent("src", isDirectory: true)
            .appendingPathComponent(packagePath, isDirectory: true)
            .appendingPathComponent(file.lastPathComponent)

        let classpath = settings.classpath
        let sourcepath = settings.sourcepath

        var arguments = [
            // Compiler messages are localized; the parser reads the English ones.
            "-J-Duser.language=en", "-J-Duser.country=US",
            "-encoding", "UTF-8",
            "-Xmaxerrs", "200", "-Xmaxwarns", "200",
            "-implicit:none",
            // Stop after flow analysis: every error a user can fix, no class generation.
            "-XDshould-stop.at=FLOW", "-XDshouldStopPolicyIfNoError=FLOW",
            "-d", workDirectory.appendingPathComponent("classes", isDirectory: true).path,
        ]
        if let release = flags.release {
            arguments += ["--release", String(release)]
        }
        arguments += flags.options
        arguments += addModulesOptions(settings.addModules)
        let classpathJars = unique(classpath)
        if !classpathJars.isEmpty {
            arguments += ["-classpath", classpathJars.map(\.path).joined(separator: ":")]
        }
        let sourceDirs = unique(sourcepath)
        if !sourceDirs.isEmpty {
            arguments += ["-sourcepath", sourceDirs.map(\.path).joined(separator: ":")]
        }
        // Every processor the project model resolved (annotationProcessor configuration),
        // Lombok included; plus Lombok from the compile classpath when the model lists no
        // Lombok at all (its old standalone behavior). Anything else means `-proc:none`.
        let processors = resolvedProcessorJars(settings: settings, classpath: classpathJars)
        if processors.isEmpty {
            arguments.append("-proc:none")
        } else {
            arguments += ["-processorpath", processors.map(\.path).joined(separator: ":")]
        }
        arguments.append(bufferFile.path)

        return JavacInvocation(
            executable: javac,
            arguments: arguments,
            environment: ["JAVA_HOME": jdk.home.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"],
            bufferFile: bufferFile
        )
    }

    /// `--add-modules a,b` for the source set's module roots, or nothing when there are none.
    /// One flag pair, so the cold CLI path and the warm server's `options` share it, and Umbra's
    /// run and debug launches reuse it for the launched JVM.
    public static func addModulesOptions(_ addModules: [String]) -> [String] {
        let modules = addModules.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !modules.isEmpty else { return [] }
        return ["--add-modules", modules.joined(separator: ",")]
    }

    /// The platform flags javac gets for `platform`, matching what the build passes:
    /// - `--release N` for a declared release, and for a toolchain JDK N that is not the one
    ///   checking (release N's API stands in for that JDK's);
    /// - `-source N -target N` when only source compatibility is declared: the build compiles
    ///   against its JDK's whole platform, so `--release` would reject APIs the build accepts;
    /// - the old `--release <language level>` for a model synced before compiler settings.
    static func platformFlags(_ platform: JavaPlatformAPI, jdkFeatureVersion: Int) -> (release: Int?, options: [String]) {
        switch platform {
        case .release(let release):
            return (self.release(languageLevel: release, jdkFeatureVersion: jdkFeatureVersion), [])
        case .toolchain(let version):
            guard version != jdkFeatureVersion else { return (nil, []) }
            return (self.release(languageLevel: version, jdkFeatureVersion: jdkFeatureVersion), [])
        case .compilerJDK(let sourceLevel):
            guard let sourceLevel, sourceLevel >= 8, sourceLevel < jdkFeatureVersion else { return (nil, []) }
            let level = sourceLevel == 8 && jdkFeatureVersion == 8 ? "1.8" : String(sourceLevel)
            // `-Xlint:-options`: no "source value 8 is obsolete" or bootstrap class path warnings.
            return (nil, ["-source", level, "-target", level, "-Xlint:-options"])
        case .legacy(let languageLevel):
            return (self.release(languageLevel: languageLevel, jdkFeatureVersion: jdkFeatureVersion), [])
        }
    }

    /// `--release N`, capped at what the JDK supports. Omitted when unknown, or on a JDK 8 (whose
    /// `javac` has no `--release`) or below level 8 (which current JDKs no longer accept).
    static func release(languageLevel: Int?, jdkFeatureVersion: Int) -> Int? {
        guard let languageLevel, languageLevel >= 8, jdkFeatureVersion >= 9 else { return nil }
        return min(languageLevel, jdkFeatureVersion)
    }

    static func isLombok(_ jar: URL) -> Bool {
        jar.pathExtension.lowercased() == "jar" && jar.lastPathComponent.lowercased().hasPrefix("lombok")
    }

    /// Every processor jar for a compile: the model's annotation-processor jars first, plus
    /// Lombok from the compile classpath when the model did not list any Lombok at all.
    /// Order-preserving and deduplicated; empty when there is nothing to run.
    static func resolvedProcessorJars(settings: JavacResolvedSettings, classpath: [URL]) -> [URL] {
        var processors = unique(settings.processorJars)
        if !processors.contains(where: isLombok), let lombok = classpath.first(where: isLombok) {
            processors.append(lombok)
        }
        return processors
    }

    private static let packagePattern = try! NSRegularExpression(pattern: #"^\s*package\s+([\w.]+)\s*;"#, options: [.anchorsMatchLines])

    /// The `package` declared in `text`, or `nil` for the unnamed package.
    static func packageDeclaration(in text: String) -> String? {
        let range = NSRange(text.startIndex..., in: text)
        guard let match = packagePattern.firstMatch(in: text, range: range),
              let name = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[name])
    }

    /// The directory the package hierarchy hangs from: the file's directory with the package's
    /// trailing path components removed, or the directory itself when it doesn't follow them.
    static func sourceRoot(for file: URL, packageName: String?) -> URL {
        var directory = file.deletingLastPathComponent().standardizedFileURL
        guard let packageName else { return directory }
        for component in packageName.split(separator: ".").reversed() {
            guard directory.lastPathComponent == component else {
                return file.deletingLastPathComponent().standardizedFileURL
            }
            directory = directory.deletingLastPathComponent()
        }
        return directory
    }

    private static func unique(_ urls: [URL]) -> [URL] {
        var seen = Set<String>()
        return urls.filter { seen.insert($0.standardizedFileURL.path).inserted }
    }
}
