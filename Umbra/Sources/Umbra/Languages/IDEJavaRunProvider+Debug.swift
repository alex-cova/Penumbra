import EditorIntelligence
import Foundation
import JavaIntelligence

/// Debug launches for Java: Gradle `run`, Maven goals, a compiled class, a single file, and tests under
/// the debugger. The provider owns the launch (the JDK, the classpath, the build tool's task); the
/// debugger (`IDEJavaRunHost.debugger`) owns the sessions it attaches.
extension IDEJavaRunProvider {

    func debugLaunch(_ configuration: JavaRunConfiguration, skippingBeforeLaunch: Bool = false) {
        guard let host else { return }
        // The program starts from what is on disk, so unsaved buffers go first (at once when there are none).
        host.afterSavingUnsaved { [weak self] in
            self?.startDebugLaunch(configuration, skippingBeforeLaunch: skippingBeforeLaunch)
        }
    }

    private func startDebugLaunch(_ configuration: JavaRunConfiguration, skippingBeforeLaunch: Bool) {
        guard let host else { return }
        guard configuration.supportsDebugLaunch else {
            host.reportRunProblem("“\(configuration.displayName)” can't be debugged yet.")
            return
        }
        if needsRunTrust(configuration) {
            withRunTrust(configuration) { [weak self] in
                self?.debugLaunch(configuration, skippingBeforeLaunch: skippingBeforeLaunch)
            }
            return
        }
        // Gradle launches have no run session to carry the before-launch steps; do them here first.
        if !skippingBeforeLaunch,
           configuration.kind == .gradle || configuration.kind == .junit || configuration.kind == .maven,
           !configuration.beforeLaunch.isEmpty {
            runBeforeLaunchSteps(for: configuration) { [weak self] in
                self?.debugLaunch(configuration, skippingBeforeLaunch: true)
            }
            return
        }
        let root = host.projectRootURL
        switch configuration.target {
        case .gradleRun(let projectPath, let taskName):
            guard root != nil else {
                host.reportRunProblem("“\(configuration.displayName)” needs an open project folder.")
                return
            }
            guard !gradle.isBusy else {
                host.reportRunProblem("Gradle is busy. Stop the running task first, then debug “\(configuration.displayName)” again.")
                return
            }
            let maxLanguageLevel = self.maxLanguageLevel
            Task { [self] in
                guard let jdk = await java.jdk.resolve(minimumFeatureVersion: maxLanguageLevel)?.installation else {
                    host.reportRunProblem(IDEMissingTool.jdk)
                    return
                }
                host.runConfigurationStore.setLast(configuration, forProject: root)
                host.refreshLastRunConfiguration()
                let debugger = host.debugger
                let breakpoints = debugger.breakpointStore.breakpoints(forProject: root)
                let muted = debugger.breakpointsMuted
                host.showDebugTab()
                do {
                    try await debugger.java.prepareAdapter(javaHome: jdk.home)
                } catch {
                    host.reportRunProblem("Could not start the debug adapter: \(error.localizedDescription)")
                    return
                }
                debugger.gradleDebugActive = true
                debugger.dap.retire()
                debugger.reconfigureSessions()
                let roots = debugSourceRoots()
                Task {
                    await debugger.java.attachForGradle(
                        suspendOnStart: configuration.suspendOnStart,
                        breakpoints: breakpoints,
                        muted: muted,
                        sourceRoots: roots,
                        gradleIsRunning: { [weak self] in self?.gradle.isRunningTasks ?? false }
                    )
                }
                host.showGradleConsole()
                let task = JavaLaunchCommand.gradleRunTask(for: projectPath, taskName: taskName ?? "run")
                gradle.runGradleTasks(
                    [task],
                    extraArguments: JavaLaunchCommand.gradleRunArguments(configuration: configuration, debug: true),
                    runsApplication: true
                )
            }
        case .classpathMain(_, let sourceFile):
            if let problem = validationProblems(for: configuration).first {
                host.reportRunProblem("“\(configuration.displayName)” can't be debugged: \(problem.message)")
                host.openRunConfigurationDraft(configuration)
                return
            }
            let epoch = launchEpoch
            Task { [self] in
                // Before-launch steps and the build come first, as for a run; Stop cancels them.
                let progress = LaunchProgress(
                    isActive: { [weak self] in self?.launchEpoch == epoch },
                    note: { _ in },
                    fail: { [weak self] in self?.host?.reportRunProblem("“\(configuration.displayName)”: \($0)") }
                )
                var chain: Set<UUID> = [configuration.id]
                guard await prepareLaunch(configuration, progress: progress, chain: &chain), launchEpoch == epoch else { return }
                guard let jdk = await resolveRunJDK(for: configuration) else {
                    host.reportRunProblem(IDEMissingTool.jdk)
                    return
                }
                guard let classpath = runtimeClasspath(forFile: URL(fileURLWithPath: sourceFile)) else {
                    host.reportRunProblem("“\(configuration.displayName)” needs a synced \(usesMaven ? "Maven" : "Gradle") project.")
                    return
                }
                let newProtocol = usesNewLaunchProtocol(configuration)
                if newProtocol, jdk.featureVersion < JavaLaunchCommand.minimumJavaForNewLaunchProtocol {
                    host.reportRunProblem("“\(configuration.displayName)”: its main method needs Java \(JavaLaunchCommand.minimumJavaForNewLaunchProtocol) or later.")
                    return
                }
                let port = JavaDebugPortPicker.pickPort(preferred: configuration.jdwpPort)
                guard let launch = JavaLaunchCommand.makeManagedLaunch(
                    configuration: configuration,
                    javaHome: jdk.home,
                    runtimeClasspath: classpath,
                    jdwpPort: port,
                    projectRoot: root,
                    extraVMArguments: addModulesArguments(forFile: URL(fileURLWithPath: sourceFile))
                        + JavaLaunchCommand.newLaunchProtocolArguments(
                            usesNewLaunchProtocol: newProtocol, jdkFeatureVersion: jdk.featureVersion, sourceLaunch: false
                        )
                ) else {
                    host.reportRunProblem("Could not build a debug launch for “\(configuration.displayName)”.")
                    return
                }
                host.runConfigurationStore.setLast(configuration, forProject: root)
                host.refreshLastRunConfiguration()
                let debugger = host.debugger
                let breakpoints = debugger.breakpointStore.breakpoints(forProject: root)
                host.showDebugTab()
                debugger.dap.retire()
                debugger.reconfigureSessions()
                await debugger.java.start(launch: launch, breakpoints: breakpoints, muted: debugger.breakpointsMuted, sourceRoots: debugSourceRoots())
            }
        case .singleFile:
            var configuration = configuration
            let port = JavaDebugPortPicker.pickPort(preferred: configuration.jdwpPort)
            configuration.jdwpPort = port
            guard let session = startRunSession(configuration) else { return }
            let debugger = host.debugger
            debugger.debugRunSession = session
            let breakpoints = debugger.breakpointStore.breakpoints(forProject: root)
            let muted = debugger.breakpointsMuted
            Task { [self, session, configuration] in
                guard let jdk = await resolveRunJDK(for: configuration) else { return }
                host.showDebugTab()
                do {
                    try await debugger.java.prepareAdapter(javaHome: jdk.home, output: .run)
                } catch {
                    host.reportRunProblem("Could not start the debug adapter: \(error.localizedDescription)")
                    return
                }
                debugger.dap.retire()
                debugger.reconfigureSessions()
                await debugger.java.attachForGradle(
                    port: port,
                    // The JVM was started suspended so the breakpoints are in before `main`; release it, as a managed launch does.
                    suspendOnStart: false,
                    breakpoints: breakpoints,
                    muted: muted,
                    sourceRoots: debugSourceRoots(),
                    gradleIsRunning: { [weak session = session] in session?.isActive ?? false }
                )
            }
        case .gradleTest:
            guard let scope = configuration.testScope else { return }
            debugTests(scope: scope, title: configuration.displayName, recording: configuration)
        case .mavenGoals(let module, let goals):
            guard root != nil else {
                host.reportRunProblem("“\(configuration.displayName)” needs an open project folder.")
                return
            }
            guard !maven.isBusy else {
                host.reportRunProblem("Maven is busy. Stop the running goal first, then debug “\(configuration.displayName)” again.")
                return
            }
            let selector = module.flatMap { mavenSelector(modulePath: $0) }
            if let module, selector == nil {
                host.reportRunProblem("There is no Maven module “\(module)”.")
                return
            }
            let maxLanguageLevel = self.maxLanguageLevel
            Task { [self] in
                guard let jdk = await java.jdk.resolve(minimumFeatureVersion: maxLanguageLevel)?.installation else {
                    host.reportRunProblem(IDEMissingTool.jdk)
                    return
                }
                host.runConfigurationStore.setLast(configuration, forProject: root)
                host.refreshLastRunConfiguration()
                let debugger = host.debugger
                let breakpoints = debugger.breakpointStore.breakpoints(forProject: root)
                let muted = debugger.breakpointsMuted
                host.showDebugTab()
                do {
                    try await debugger.java.prepareAdapter(javaHome: jdk.home, output: .maven)
                } catch {
                    host.reportRunProblem("Could not start the debug adapter: \(error.localizedDescription)")
                    return
                }
                debugger.dap.retire()
                debugger.reconfigureSessions()
                let roots = debugSourceRoots()
                Task {
                    await debugger.java.attachForGradle(
                        suspendOnStart: configuration.suspendOnStart,
                        breakpoints: breakpoints,
                        muted: muted,
                        sourceRoots: roots,
                        gradleIsRunning: { [weak self] in self?.maven.isRunningGoals ?? false }
                    )
                }
                host.showMavenConsole()
                maven.runGoals(
                    goals,
                    module: selector,
                    extraArguments: mavenGoalArguments(configuration, goals: goals, debug: true)
                )
            }
        case .mavenTest:
            guard let scope = configuration.mavenTestScope else { return }
            debugTests(scope: scope, title: configuration.displayName, recording: configuration)
        }
    }

    /// Runs tests under the debugger: Gradle starts the test JVM with `--debug-jvm`, which waits on
    /// the JDWP port until the adapter attaches, then the breakpoints stop in the tests. The
    /// results still arrive in the Test Results tab.
    func debugTests(scope: JavaTestRunScope, title: String, recording: JavaRunConfiguration? = nil) {
        guard let host else { return }
        let mavenRun = usesMaven
        guard host.projectRootURL != nil, gradle.isActive || mavenRun else {
            host.reportRunProblem("Debugging tests needs a Gradle project.")
            return
        }
        recordTestRun(scope: scope, debug: true, from: recording)
        if mavenRun {
            guard !maven.isBusy else {
                host.reportRunProblem("Maven is busy. Stop the running goal first, then debug ‘\(title)’ again.")
                return
            }
        } else {
            let selected = JavaTestRunner.executionTaskPaths(scope: scope, model: gradle.model, debug: false)
            guard selected.count == 1, selected[0].hasPrefix(":") else {
                host.reportRunProblem("Debugging Gradle tests requires one qualified test task.")
                return
            }
            guard !gradle.isBusy, !gradleTestLaunchPending else {
                host.reportRunProblem("Gradle is busy. Stop the running task first, then debug ‘\(title)’ again.")
                return
            }
        }
        let sourceFile: URL? = switch scope {
        case .testClass(let testClass): testClass.sourceFile
        case .testMethod(let method, _): method.sourceFile
        case .allInModule, .tests: nil
        }
        let classpath = sourceFile.flatMap { runtimeClasspath(forFile: $0) } ?? []
        let maxLanguageLevel = self.maxLanguageLevel
        Task { [self] in
            guard let jdk = await java.jdk.resolve(minimumFeatureVersion: maxLanguageLevel)?.installation else {
                host.reportRunProblem(IDEMissingTool.jdk)
                return
            }
            let debugger = host.debugger
            let breakpoints = debugger.breakpointStore.breakpoints(forProject: host.projectRootURL)
            let muted = debugger.breakpointsMuted
            host.showDebugTab()
            do {
                try await debugger.java.prepareAdapter(javaHome: jdk.home)
            } catch {
                host.reportRunProblem("Could not start the debug adapter: \(error.localizedDescription)")
                return
            }
            debugger.gradleDebugActive = true
            debugger.dap.retire()
            debugger.reconfigureSessions()
            host.testResults.beginRun(label: "Debugging \(title)…", scope: scope, debug: true)
            let roots = debugSourceRoots()
            Task {
                await debugger.java.attachForGradle(
                    suspendOnStart: false,
                    breakpoints: breakpoints,
                    muted: muted,
                    sourceRoots: roots,
                    classpath: classpath,
                    gradleIsRunning: { [weak self] in
                        mavenRun ? (self?.maven.isRunningGoals ?? false) : (self?.gradle.isRunningTasks ?? false)
                    }
                )
            }
            if mavenRun {
                startMavenTests(scope: scope, debug: true)
            } else {
                startGradleTests(scope: scope, debug: true, recording: recording)
            }
        }
    }
}
