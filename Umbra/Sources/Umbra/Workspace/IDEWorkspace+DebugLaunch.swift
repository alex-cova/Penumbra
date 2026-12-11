import AppKit
import EditorIntelligence
import JavaIntelligence
import Penumbra
import SwiftUI

/// Debug launches: Gradle, Maven, JUnit and plain Java, and Rerun.
extension IDEWorkspace {
    /// Rerun in the Debug tool window: the last debugged tests, else the last configuration.
    func rerunDebugSession() {
        if testResults.lastRunWasDebug, testResults.lastScope != nil {
            rerunTests(failedOnly: false, debug: true)
        } else {
            debugLastConfiguration()
        }
    }

    func debugLaunch(_ configuration: JavaRunConfiguration, skippingBeforeLaunch: Bool = false) {
        // The program starts from what is on disk, so unsaved buffers go first (at once when there are none).
        afterSavingUnsaved { [self] in
            startDebugLaunch(configuration, skippingBeforeLaunch: skippingBeforeLaunch)
        }
    }

    private func startDebugLaunch(_ configuration: JavaRunConfiguration, skippingBeforeLaunch: Bool) {
        guard configuration.supportsDebugLaunch else {
            reportRunProblem("“\(configuration.displayName)” can't be debugged yet.")
            return
        }
        // Gradle launches have no run session to carry the before-launch steps; do them here first.
        if !skippingBeforeLaunch,
           configuration.kind == .gradle || configuration.kind == .junit || configuration.kind == .maven,
           !configuration.beforeLaunch.isEmpty {
            javaRun.runBeforeLaunchSteps(for: configuration) { [self] in
                debugLaunch(configuration, skippingBeforeLaunch: true)
            }
            return
        }
        let root = project.rootURL
        switch configuration.target {
        case .gradleRun(let projectPath, let taskName):
            guard root != nil else {
                reportRunProblem("“\(configuration.displayName)” needs an open project folder.")
                return
            }
            guard !gradle.isBusy else {
                reportRunProblem("Gradle is busy. Stop the running task first, then debug “\(configuration.displayName)” again.")
                return
            }
            let maxLanguageLevel = javaRun.maxLanguageLevel
            Task { [self] in
                let jdk = await javaSupport.jdk.resolve(minimumFeatureVersion: maxLanguageLevel)?.installation
                guard let jdk else {
                    reportRunProblem("No JDK found for debugging.")
                    return
                }
                runConfigurationStore.setLast(configuration, forProject: root)
                refreshLastRunConfiguration()
                let breakpoints = debugger.breakpointStore.breakpoints(forProject: root)
                let muted = debugger.breakpointsMuted
                showBottomTab(.debug)
                do {
                    try await debugger.java.prepareAdapter(javaHome: jdk.home)
                } catch {
                    reportRunProblem("Could not start the debug adapter: \(error.localizedDescription)")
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
                showGradleOutput()
                let task = JavaLaunchCommand.gradleRunTask(for: projectPath, taskName: taskName ?? "run")
                gradle.runGradleTasks(
                    [task],
                    extraArguments: JavaLaunchCommand.gradleRunArguments(configuration: configuration, debug: true),
                    runsApplication: true
                )
            }
        case .classpathMain(_, let sourceFile):
            if let problem = validationProblems(for: configuration).first {
                reportRunProblem("“\(configuration.displayName)” can't be debugged: \(problem.message)")
                runConfigurationDraft = configuration
                return
            }
            let epoch = javaRun.launchEpoch
            Task { [self] in
                // Before-launch steps and the build come first, as for a run; Stop cancels them.
                let progress = IDEJavaRunProvider.LaunchProgress(
                    isActive: { [weak self] in self?.javaRun.launchEpoch == epoch },
                    note: { _ in },
                    fail: { [weak self] in self?.reportRunProblem("“\(configuration.displayName)”: \($0)") }
                )
                var chain: Set<UUID> = [configuration.id]
                guard await javaRun.prepareLaunch(configuration, progress: progress, chain: &chain), javaRun.launchEpoch == epoch else { return }
                guard let jdk = await javaRun.resolveRunJDK(for: configuration) else {
                    reportRunProblem("No JDK found for debugging.")
                    return
                }
                guard let classpath = javaRun.runtimeClasspath(forFile: URL(fileURLWithPath: sourceFile)) else {
                    let build = javaSupport.maven.isActive && !gradle.isActive ? "Maven" : "Gradle"
                    reportRunProblem("“\(configuration.displayName)” needs a synced \(build) project.")
                    return
                }
                let newProtocol = javaRun.usesNewLaunchProtocol(configuration)
                if newProtocol, jdk.featureVersion < JavaLaunchCommand.minimumJavaForNewLaunchProtocol {
                    reportRunProblem("“\(configuration.displayName)”: its main method needs Java \(JavaLaunchCommand.minimumJavaForNewLaunchProtocol) or later.")
                    return
                }
                let port = JavaDebugPortPicker.pickPort(preferred: configuration.jdwpPort)
                guard let launch = JavaLaunchCommand.makeManagedLaunch(
                    configuration: configuration,
                    javaHome: jdk.home,
                    runtimeClasspath: classpath,
                    jdwpPort: port,
                    projectRoot: root,
                    extraVMArguments: javaRun.addModulesArguments(forFile: URL(fileURLWithPath: sourceFile))
                        + JavaLaunchCommand.newLaunchProtocolArguments(
                            usesNewLaunchProtocol: newProtocol, jdkFeatureVersion: jdk.featureVersion, sourceLaunch: false
                        )
                ) else {
                    reportRunProblem("Could not build a debug launch for “\(configuration.displayName)”.")
                    return
                }
                runConfigurationStore.setLast(configuration, forProject: root)
                refreshLastRunConfiguration()
                let breakpoints = debugger.breakpointStore.breakpoints(forProject: root)
                showBottomTab(.debug)
                debugger.dap.retire()
                debugger.reconfigureSessions()
                await debugger.java.start(launch: launch, breakpoints: breakpoints, muted: debugger.breakpointsMuted, sourceRoots: debugSourceRoots())
            }
        case .singleFile:
            var configuration = configuration
            let port = JavaDebugPortPicker.pickPort(preferred: configuration.jdwpPort)
            configuration.jdwpPort = port
            guard let session = javaRun.startRunSession(configuration) else { return }
            debugger.debugRunSession = session
            let breakpoints = debugger.breakpointStore.breakpoints(forProject: root)
            let muted = debugger.breakpointsMuted
            Task { [self, session] in
                guard let jdk = await javaRun.resolveRunJDK(for: configuration) else { return }
                showBottomTab(.debug)
                do {
                    try await debugger.java.prepareAdapter(javaHome: jdk.home, output: .run)
                } catch {
                    reportRunProblem("Could not start the debug adapter: \(error.localizedDescription)")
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
                reportRunProblem("“\(configuration.displayName)” needs an open project folder.")
                return
            }
            guard !maven.isBusy else {
                reportRunProblem("Maven is busy. Stop the running goal first, then debug “\(configuration.displayName)” again.")
                return
            }
            let selector = module.flatMap { javaRun.mavenSelector(modulePath: $0) }
            if let module, selector == nil {
                reportRunProblem("There is no Maven module “\(module)”.")
                return
            }
            let maxLanguageLevel = javaRun.maxLanguageLevel
            Task { [self] in
                let jdk = await javaSupport.jdk.resolve(minimumFeatureVersion: maxLanguageLevel)?.installation
                guard let jdk else {
                    reportRunProblem("No JDK found for debugging.")
                    return
                }
                runConfigurationStore.setLast(configuration, forProject: root)
                refreshLastRunConfiguration()
                let breakpoints = debugger.breakpointStore.breakpoints(forProject: root)
                let muted = debugger.breakpointsMuted
                showBottomTab(.debug)
                do {
                    try await debugger.java.prepareAdapter(javaHome: jdk.home, output: .maven)
                } catch {
                    reportRunProblem("Could not start the debug adapter: \(error.localizedDescription)")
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
                showMavenOutput()
                maven.runGoals(
                    goals,
                    module: selector,
                    extraArguments: javaRun.mavenGoalArguments(configuration, goals: goals, debug: true)
                )
            }
        case .mavenTest:
            guard let scope = configuration.mavenTestScope else { return }
            debugTests(scope: scope, title: configuration.displayName, recording: configuration)
        }
    }

    func debugLastConfiguration() {
        guard var configuration = lastRunConfiguration ?? javaRun.activeRunConfiguration() else { return }
        configuration.launchMode = .debug
        debugLaunch(configuration)
    }
}
