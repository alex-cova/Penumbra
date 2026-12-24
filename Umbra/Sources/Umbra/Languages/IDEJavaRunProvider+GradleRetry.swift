import AppKit
import JavaIntelligence

extension IDEJavaRunProvider {
    enum GradleRetryScope {
        case complete, failed, selection
    }

    func retryGradleTests(_ scope: GradleRetryScope) {
        guard let host, let summary = host.testResults.gradle.summary,
              summary.state != .running, gradle.rootURL == summary.root,
              !gradle.isBusy, !gradleTestLaunchPending else { return }

        gradleTestLaunchPending = true
        let epoch = launchEpoch
        let presentation = host.testResults.gradle
        Task { [weak self] in
            guard let self else { return }
            var handedOff = false
            defer { if !handedOff { self.gradleTestLaunchPending = false } }
            if let configuration = await GradleTestHistory.shared.freshLaunch(for: summary) {
                guard launchEpoch == epoch, gradle.rootURL == summary.root, presentation.summary?.id == summary.id else { return }
                guard scope == .complete else {
                    presentation.showActionMessage("This configuration has steps to run before the tests. Rerun all of its tests instead.")
                    return
                }
                handedOff = true
                gradleTestLaunchPending = false
                gradleRerunOrigin = (summary.original ?? summary.id, epoch)
                launch(configuration)
                return
            }
            let recipe: GradleLaunchSnapshot
            do {
                recipe = try await Self.verifiedLaunch(summary)
            } catch {
                presentation.showActionMessage("""
                    This test run cannot be repeated as it was. Start the tests again from the project. \
                    \(error.localizedDescription)
                    """)
                return
            }
            guard launchEpoch == epoch, gradle.rootURL == summary.root,
                  presentation.summary?.id == summary.id else { return }
            guard GradleTestRetryPlan.supportsTaskRerun(recipe.gradleVersion) else {
                presentation.showActionMessage("""
                    Umbra cannot rerun tests with \
                    \(recipe.gradleVersion.map { "Gradle \($0)" } ?? "this version of Gradle"). Run them again from the \
                    project.
                    """)
                return
            }

            let invocations: [GradleTestRetryPlan.Invocation]
            switch scope {
            case .complete:
                guard let invocation = GradleTestRetryPlan.complete(
                    tasks: recipe.tasks, arguments: recipe.arguments, includedBuild: recipe.retryBuild
                ) else {
                    presentation.showActionMessage("Umbra could not tell which Gradle tasks this run used. Run the tests again from the project.")
                    return
                }
                invocations = [invocation]
            case .failed, .selection:
                let candidates = scope == .failed ? presentation.failedTests() : presentation.selectedTests()
                guard !candidates.isEmpty else {
                    presentation.showActionMessage("There are no tests here to run again. Select one or more tests first.")
                    return
                }
                let classes = await java.allTestClasses()
                let resolution = Self.retryTargets(candidates, classes: classes, root: summary.root)
                guard resolution.unavailable == 0, !resolution.targets.isEmpty else {
                    presentation.showActionMessage("""
                        \(resolution.unavailable) of the selected tests cannot be run on their own. Rerun all tests \
                        instead.
                        """)
                    return
                }
                if !resolution.broadened.isEmpty,
                   !(await Self.confirmBroaderRetry(filters: resolution.broadened)) { return }
                invocations = GradleTestRetryPlan.granular(targets: resolution.targets, arguments: recipe.arguments)
                guard !invocations.isEmpty else {
                    presentation.showActionMessage("Umbra could not tell which Gradle tasks run the selected tests. Rerun all tests instead.")
                    return
                }
            }

            for invocation in invocations {
                guard launchEpoch == epoch, gradle.rootURL == summary.root else { return }
                let outcome = await runGradleTestInvocation(
                    root: summary.root, tasks: invocation.tasks, arguments: invocation.arguments,
                    original: summary.original ?? summary.id, replay: recipe, retryBuild: invocation.includedBuild
                )
                switch outcome {
                case .finished: continue
                case .notStarted, .failed, .cancelled, .timedOut: return
                }
            }
        }
    }

    @concurrent private static func verifiedLaunch(_ summary: GradleTestHistory.Summary) async throws -> GradleLaunchSnapshot {
        let recipe = try GradleLaunchSnapshot.load(from: GradleTestHistory.shared.directory(for: summary.id))
        try recipe.validate(root: summary.root)
        return recipe
    }

    private static func retryTargets(
        _ candidates: [GradleTestSession.Node], classes: [JavaTestClass], root: URL
    ) -> (targets: Set<GradleTestRetryPlan.Target>, broadened: Set<String>, unavailable: Int) {
        var targets: Set<GradleTestRetryPlan.Target> = []
        var broadened: Set<String> = []
        var unavailable = 0
        let rootPath = GradleBuildIdentity.canonicalPath(root)
        for test in candidates {
            let event = test.event
            guard let task = event.task, task.hasPrefix(":"), !task.contains("*"),
                  let className = event.className, !className.contains("*") else {
                unavailable += 1
                continue
            }
            let publishedMethod = event.methodName ?? event.name
            if event.build != rootPath {
                guard let name = event.includedBuildName,
                      let build = GradleTestRetryPlan.IncludedBuild(name: name, path: event.build),
                      let filter = Self.journalFilter(className: className, method: event.methodName) else {
                    unavailable += 1
                    continue
                }
                broadened.insert(filter)
                targets.insert(.init(task: task, filter: filter, includedBuild: build))
                continue
            }
            guard let declaration = classes.first(where: {
                      $0.gradleTaskPath == task && ($0.qualifiedName == className || $0.methods.contains { $0.className == className })
                  }) else {
                if let filter = Self.journalFilter(className: className, method: event.methodName) {
                    broadened.insert(filter)
                    targets.insert(.init(task: task, filter: filter))
                } else {
                    unavailable += 1
                }
                continue
            }
            var filter = className
            var scopeIsBroader = true
            if let name = publishedMethod,
               let method = declaration.methods.first(where: { $0.className == className && $0.methodName == name }) {
                filter = method.gradleTestFilter(includeMethod: true)
                // A method selector can also select parameterized or repeated invocations.
                // Require confirmation except for the verified plain JUnit 4 case.
                scopeIsBroader = method.framework != .junit4 || event.name != name
            }
            if scopeIsBroader { broadened.insert(filter) }
            targets.insert(.init(task: task, filter: filter))
        }
        return (targets, broadened, unavailable)
    }

    private static func journalFilter(className: String, method: String?) -> String? {
        guard className.wholeMatch(of: /[\p{L}_$][\p{L}\p{N}_$]*(\.[\p{L}_$][\p{L}\p{N}_$]*)*/) != nil else {
            return nil
        }
        if let method, method.wholeMatch(of: /[\p{L}_$][\p{L}\p{N}_$]*/) != nil {
            return className + "." + method
        }
        return className
    }

    private static func confirmBroaderRetry(filters: Set<String>) async -> Bool {
        let preview = filters.sorted().prefix(4).joined(separator: "\n")
        let remaining = filters.count > 4 ? "\n…and \(filters.count - 4) more" : ""
        var alert = IDEAlert.confirm(
            "Run the whole method or class?",
            detail: "Gradle cannot run only the failed cases, so tests that passed may run again too.\n\n" + preview + remaining,
            confirm: "Run Tests")
        return await alert.confirms(in: NSApp.keyWindow)
    }
}
