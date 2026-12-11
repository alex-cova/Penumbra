import AppKit
import EditorIntelligence
import JavaIntelligence
import Penumbra
import SwiftUI

/// Running and debugging tests, and opening what a test result points at.
extension IDEWorkspace {
    // MARK: - Running and debugging tests

    func runTests(scope: JavaTestRunScope, title: String, recording: JavaRunConfiguration? = nil) {
        javaRun.runTests(scope: scope, title: title, recording: recording)
    }

    /// Runs tests under the debugger: Gradle starts the test JVM with `--debug-jvm`, which waits on
    /// the JDWP port until the adapter attaches, then the breakpoints stop in the tests. The
    /// results still arrive in the Test Results tab.
    func debugTests(scope: JavaTestRunScope, title: String, recording: JavaRunConfiguration? = nil) {
        let mavenRun = javaSupport.maven.isActive && !gradle.isActive
        guard project.rootURL != nil, gradle.isActive || mavenRun else {
            reportRunProblem("Debugging tests needs a Gradle project.")
            return
        }
        javaRun.recordTestRun(scope: scope, debug: true, from: recording)
        if mavenRun {
            guard !maven.isBusy else {
                reportRunProblem("Maven is busy. Stop the running goal first, then debug ‘\(title)’ again.")
                return
            }
        } else {
            let selected = JavaTestRunner.executionTaskPaths(scope: scope, model: gradle.model, debug: false)
            guard selected.count == 1, selected[0].hasPrefix(":") else {
                reportRunProblem("Debugging Gradle tests requires one qualified test task.")
                return
            }
            guard !gradle.isBusy, !javaRun.gradleTestLaunchPending else {
                reportRunProblem("Gradle is busy. Stop the running task first, then debug ‘\(title)’ again.")
                return
            }
        }
        let sourceFile: URL? = switch scope {
        case .testClass(let testClass): testClass.sourceFile
        case .testMethod(let method, _): method.sourceFile
        case .allInModule, .tests: nil
        }
        let classpath = sourceFile.flatMap { javaRun.runtimeClasspath(forFile: $0) } ?? []
        let maxLanguageLevel = javaRun.maxLanguageLevel
        Task { [self] in
            guard let jdk = await javaSupport.jdk.resolve(minimumFeatureVersion: maxLanguageLevel)?.installation else {
                reportRunProblem("No JDK found for debugging.")
                return
            }
            let breakpoints = debugger.breakpointStore.breakpoints(forProject: project.rootURL)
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
            testResults.beginRun(label: "Debugging \(title)…", scope: scope, debug: true)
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
                javaRun.startMavenTests(scope: scope, debug: true)
            } else {
                javaRun.startGradleTests(scope: scope, debug: true, recording: recording)
            }
        }
    }

    /// Rerun (⌃⌥R in the Test Results tab): the last test run again, debugged if it was.
    func rerunTests(failedOnly: Bool, debug: Bool? = nil) {
        if gradle.isActive, testResults.gradle.summary != nil, debug != true {
            javaRun.retryGradleTests(failedOnly ? .failed : .complete)
            return
        }
        // A run another build system began (SwiftPM) repeats itself; it has no Gradle scope.
        if testResults.lastScope == nil, let handler = testResults.rerunHandler {
            handler(failedOnly)
            return
        }
        guard let last = testResults.lastScope else { return }
        let scope = failedOnly ? (testResults.failedScope ?? last) : last
        let title = testResults.title(for: scope)
        if debug ?? testResults.lastRunWasDebug {
            debugTests(scope: scope, title: title)
        } else {
            javaRun.runTests(scope: scope, title: title, instrumentation: testResults.lastInstrumentation)
        }
    }

    func openGradleTestSource(_ event: GradleTestEvent) {
        guard let root = gradle.rootURL, event.build == GradleBuildIdentity.canonicalPath(root),
              let type = event.className, let task = event.task else { return }
        Task { [self] in
            let classes = await javaSupport.allTestClasses()
            guard gradle.rootURL == root else { return }
            let declarations = classes.filter { $0.gradleTaskPath == task }
            if let method = declarations.lazy.flatMap(\.methods).first(where: {
                $0.className == type && $0.methodName == (event.methodName ?? event.name)
            }) {
                revealDebugStop(file: method.sourceFile, line: method.line)
            } else if let declaration = declarations.first(where: { $0.qualifiedName == type }) {
                revealDebugStop(file: declaration.sourceFile, line: 1)
            }
        }
    }

    func openGradleStackFrame(_ frame: IDEStackFrameReference, event: GradleTestEvent) {
        let root = gradle.rootURL.map { GradleBuildIdentity.canonicalPath($0) }
        guard event.build == root else { return }
        if let module = gradle.model?.subprojects.first(where: { $0.path == event.module }) {
            let testSet = module.testTasks.first(where: { $0.path == event.task })?.sourceSetName
            let ordered = module.sourceSets.filter { $0.name == testSet } + module.sourceSets.filter { $0.name != testSet }
            let path = frame.className.split(separator: ".").dropLast().joined(separator: "/")
            let relative = path.isEmpty ? frame.fileName : path + "/" + frame.fileName
            for source in ordered {
                for folder in source.sourceDirs {
                    let candidate = folder.appendingPathComponent(relative)
                    if FileManager.default.fileExists(atPath: candidate.path) {
                        revealDebugStop(file: candidate, line: frame.line)
                        return
                    }
                }
            }
        }
        openStackFrame(frame)
    }

    /// Opens a test case at the reported failure location, or at its method.
    func openTestSource(_ testCase: IDETestCaseResult) {
        if let file = testCase.sourceFile, let line = testCase.line, line > 0,
           FileManager.default.fileExists(atPath: file.path) {
            revealDebugStop(file: file, line: line)
            return
        }
        Task { [self] in
            let classes = await javaSupport.allTestClasses()
            let methodName = String(testCase.name.prefix { $0 != "(" && $0 != "[" && $0 != " " })
            if let method = classes.lazy.flatMap(\.methods).first(where: { $0.className == testCase.className && $0.methodName == methodName }) {
                revealDebugStop(file: method.sourceFile, line: method.line)
            } else if let file = testCase.sourceFile {
                revealDebugStop(file: file, line: testCase.line ?? 1)
            }
        }
    }

    /// Runs or debugs one test case from the Test Results tree.
    func runTestCase(_ testCase: IDETestCaseResult, debug: Bool) {
        Task { [self] in
            let classes = await javaSupport.allTestClasses()
            let methodName = String(testCase.name.prefix { $0 != "(" && $0 != "[" && $0 != " " })
            guard let testClass = classes.first(where: { $0.methods.contains { $0.className == testCase.className } }),
                  let method = testClass.methods.first(where: { $0.className == testCase.className && $0.methodName == methodName }) else {
                reportRunProblem("Cannot find the test ‘\(testCase.name)’ in the project.")
                return
            }
            let scope = JavaTestRunScope.testMethod(method, taskPath: testClass.gradleTaskPath)
            if debug { debugTests(scope: scope, title: "\(methodName)()") } else { runTests(scope: scope, title: "\(methodName)()") }
        }
    }

    /// Opens `File.java:N` of a stack frame: the class's package path under a source root.
    func openStackFrame(_ frame: IDEStackFrameReference) {
        var components = frame.className.split(separator: ".").map(String.init)
        components.removeLast()
        let relative = (components + [frame.fileName]).joined(separator: "/")
        for root in debugSourceRoots() {
            let candidate = root.appendingPathComponent(relative)
            if FileManager.default.fileExists(atPath: candidate.path) {
                revealDebugStop(file: candidate, line: frame.line)
                return
            }
        }
        reportRunProblem("\(frame.fileName) is not in the project's sources.")
    }

    /// The test a Structure node stands for in the active test class: the class, or one method.
    func structureTestTarget(for node: StructureNode) -> (scope: JavaTestRunScope, title: String)? {
        guard let testClass = runEligibility.activeJavaTestClass, !testClass.methods.isEmpty else { return nil }
        let name = String(node.title.prefix { $0 != "(" && $0 != "<" && $0 != " " && $0 != ":" })
        switch node.kind {
        case .method:
            guard let method = testClass.methods.first(where: { $0.methodName == name }) else { return nil }
            return (.testMethod(method, taskPath: testClass.gradleTaskPath), "\(method.methodName)()")
        case .type:
            let simpleName = Self.simpleName(testClass.qualifiedName).split(separator: ".").last.map(String.init)
            guard name == simpleName else { return nil }
            return (.testClass(testClass), name)
        default:
            return nil
        }
    }
}
