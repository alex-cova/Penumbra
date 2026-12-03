import EditorIntelligence
import Foundation
import GitIntelligence
import JavaIntelligence
import os

struct Runner {
    let audit: URL
    let fixture: URL
    let log: Log
    let work: URL

    func run(persistOnly: Bool) async {
        let persistRoot = work.appendingPathComponent("index-persist")
        if persistOnly {
            await persistCheck(indexRoot: persistRoot)
            return
        }
        let coldRoot = work.appendingPathComponent("index-cold-\(ProcessInfo.processInfo.processIdentifier)")
        let coldStart = ContinuousClock.now
        let project: LoadedProject
        do {
            project = try await loadProject(fixture: fixture, indexRoot: coldRoot, force: true)
        } catch {
            log.line("INDEX cold FAIL \(error)")
            return
        }
        log.line("INDEX sources \(project.sourceMilliseconds)ms \(project.sourceEvents.joined(separator: "; "))")
        log.line("INDEX names \(project.nameMilliseconds)ms \(project.nameEvents.joined(separator: "; "))")
        log.line("INDEX classes shard \(project.shardClasses) project \(await project.index.projectClassStubs().count)")

        let ready = await timeUntilNavigationWorks(project)
        log.line("SCENARIO cold-open \(ready.passed ? "PASS" : "FAIL") \(milliseconds(ContinuousClock.now - coldStart))ms \(ready.detail)")

        await completion(project)
        await inspections(project)
        await navigation(project)
        await referenceGraph(project)
        await refactorings(project)
        await debug()
        await debugSurfaces()
        await tests()
        await gitHunks()
        await localHistory()
        await formatter()
        await responsiveness(project)
        staticEvidence()
        await persistSeed(indexRoot: persistRoot)
        log.line("MEMORY rss_mb \(String(format: "%.1f", rssMegabytes()))")
    }

    private func persistSeed(indexRoot: URL) async {
        do {
            let project = try await loadProject(fixture: fixture, indexRoot: indexRoot, force: true)
            log.line("INDEX persist-seed sources \(project.sourceMilliseconds)ms names \(project.nameMilliseconds)ms")
        } catch {
            log.line("INDEX persist-seed FAIL \(error)")
        }
    }

    private func persistCheck(indexRoot: URL) async {
        do {
            let project = try await loadProject(fixture: fixture, indexRoot: indexRoot, force: false)
            let skipped = project.sourceEvents.filter { $0.contains("skipped") }.count
            let nameSkipped = project.nameEvents.filter { $0.contains("skipped") }.count
            log.line("INDEX persist-reload sources \(project.sourceMilliseconds)ms skipped \(skipped)/\(project.sourceEvents.count) \(project.sourceEvents.joined(separator: "; "))")
            log.line("INDEX persist-reload names \(project.nameMilliseconds)ms skipped \(nameSkipped)/\(project.nameEvents.count) \(project.nameEvents.joined(separator: "; "))")
            let shard = project.paths.projectNameIndexShard(for: project.roots[0])
            let exists = FileManager.default.fileExists(atPath: shard.path)
            log.line("INDEX refs.idx exists \(exists) path \(shard.path)")
        } catch {
            log.line("INDEX persist-reload FAIL \(error)")
        }
    }

    private func timeUntilNavigationWorks(_ project: LoadedProject) async -> (passed: Bool, detail: String) {
        let started = ContinuousClock.now
        do {
            let completion = try await complete(project, marker: "members", invocation: 1, filter: .all)
            let labels = completion.ranked.prefix(8).joined(separator: ",")
            let hit = try symbolCaret("call-apply", under: project.fixture)
            let document = makeDocument(url: hit.url, text: hit.text, utf16Offset: hit.offset)
            let (_, _, _, definition) = await prepareProviders(project)
            let result = await definition.provide(context: navigationContext(document, kind: .definition))
            let target = result?.locations.first?.url?.lastPathComponent ?? "none"
            let elapsed = milliseconds(ContinuousClock.now - started)
            let passed = completion.ranked.contains("id") && target != "none"
            return (passed, "navigation_ms \(elapsed) members [\(labels)] definition \(target)")
        } catch {
            return (false, String(describing: error))
        }
    }

    private struct CompletionSample {
        let ranked: [String]
        let rawCount: Int
        let milliseconds: Int
        let importEdits: Int
    }

    private func complete(
        _ project: LoadedProject, marker: String, invocation: Int, filter: CompletionContext.Filter,
        sourceText: String? = nil, sourceURL: URL? = nil, sourceOffset: Int? = nil
    ) async throws -> CompletionSample {
        let hit = try findCaret(marker, under: project.fixture)
        let text = sourceText ?? hit.text
        let url = sourceURL ?? hit.url
        let offset = sourceOffset ?? hit.offset
        let document = makeDocument(url: url, text: text, utf16Offset: offset)
        let context = makeCompletionContext(document: document, trigger: .manual, invocationCount: invocation, filter: filter)
        let provider = JavaCompletionProvider(index: project.index)
        let started = ContinuousClock.now
        let items = await provider.provide(context: context)
        let elapsed = milliseconds(ContinuousClock.now - started)
        let ranked = DefaultRanker().rankSynchronously(items: items, prefix: context.prefix).map(\.item.label)
        let imports = items.filter { $0.label == "Box" }.first?.additionalEdits.count ?? 0
        return CompletionSample(ranked: ranked, rawCount: items.count, milliseconds: elapsed, importEdits: imports)
    }

    private func completion(_ project: LoadedProject) async {
        do {
            var samples: [Int] = []
            var last = try await complete(project, marker: "members", invocation: 1, filter: .all)
            samples.append(last.milliseconds)
            for _ in 0..<19 {
                last = try await complete(project, marker: "members", invocation: 1, filter: .all)
                samples.append(last.milliseconds)
            }
            let warm = Array(samples.dropFirst())
            log.line("COMPLETION members cold \(samples[0])ms median \(median(warm))ms p95 \(percentile(warm, 0.95))ms top \(last.ranked.prefix(8).joined(separator: ","))")
            let hasID = last.ranked.contains("id")
            let hasLabel = last.ranked.contains("label")
            log.line("COMPLETION members-present \(hasID && hasLabel)")

            let expected = try await complete(project, marker: "expected", invocation: 1, filter: .all)
            log.line("COMPLETION expected top \(expected.ranked.prefix(8).joined(separator: ",")) ms \(expected.milliseconds)")

            let imported = try await complete(project, marker: "autoimport", invocation: 1, filter: .all)
            let box = imported.ranked.firstIndex(of: "Box").map(String.init) ?? "absent"
            log.line("COMPLETION autoimport Box rank \(box) additionalEdits \(imported.importEdits) top \(imported.ranked.prefix(6).joined(separator: ","))")

            let second = try await complete(project, marker: "second", invocation: 2, filter: .all)
            log.line("COMPLETION second-invocation count \(second.rawCount) vs basic \(last.rawCount) top \(second.ranked.prefix(8).joined(separator: ","))")

            let chainSource = """
            package com.umbra.audit.core.complete;
            import com.umbra.audit.api.Widget;
            public final class ChainSite {
                public String pick(Widget widget) {
                    String known = "x";
                    return ;
                }
            }
            """
            let chainURL = project.fixture.appendingPathComponent("probes/src/main/java/com/umbra/audit/core/complete/ChainSite.java")
            guard let chainCaret = chainSource.range(of: "return "),
                  let chainUTF16 = chainCaret.upperBound.samePosition(in: chainSource.utf16) else {
                log.line("COMPLETION chain FAIL no caret")
                throw AuditError("chain caret")
            }
            let chainOffset = chainSource.utf16.distance(from: chainSource.utf16.startIndex, to: chainUTF16)
            let chainFirst = try await complete(
                project, marker: "members", invocation: 1, filter: .all,
                sourceText: chainSource, sourceURL: chainURL, sourceOffset: chainOffset
            )
            let chainSecond = try await complete(
                project, marker: "members", invocation: 2, filter: .all,
                sourceText: chainSource, sourceURL: chainURL, sourceOffset: chainOffset
            )
            let chainLabels = chainSecond.ranked.filter { $0.contains("widget.") }
            log.line("COMPLETION chain invocation1 hasKnown \(chainFirst.ranked.contains("known")) hasChain \(chainFirst.ranked.contains { $0.contains("widget.") }) top \(chainFirst.ranked.prefix(6).joined(separator: ","))")
            log.line("COMPLETION chain invocation2 chains \(chainLabels.prefix(4).joined(separator: ",")) ms \(chainSecond.milliseconds)")

            let smart = try await complete(project, marker: "expected", invocation: 1, filter: .all)
            _ = smart
            let postfix = try await complete(project, marker: "postfix", invocation: 1, filter: .templates)
            log.line("COMPLETION postfix top \(postfix.ranked.prefix(8).joined(separator: ",")) raw \(postfix.rawCount)")
            let live = try await complete(project, marker: "live", invocation: 1, filter: .templates)
            log.line("COMPLETION live top \(live.ranked.prefix(8).joined(separator: ",")) raw \(live.rawCount)")

            let brokenHit = try findCaret("broken-members", under: project.fixture)
            let broken = try await complete(
                project, marker: "members", invocation: 1, filter: .all,
                sourceText: brokenHit.text, sourceURL: brokenHit.url, sourceOffset: brokenHit.offset
            )
            log.line("COMPLETION broken-body top \(broken.ranked.prefix(8).joined(separator: ",")) ms \(broken.milliseconds) hasId \(broken.ranked.contains("id"))")
        } catch {
            log.line("COMPLETION FAIL \(error)")
        }
    }

    private func inspections(_ project: LoadedProject) async {
        let directory = project.fixture.appendingPathComponent("problems/src/main/java")
        var files = javaFiles(under: directory)
        let dead = project.fixture.appendingPathComponent("core/src/main/java/com/umbra/audit/core/flow/DeadBranch.java")
        files.append(dead)
        var profile = JavaInspectionProfile.standard()
        profile.disabled.remove("parameter-hides-field")
        let inspector = JavaBatchInspector(index: project.index)
        let options = JavaBatchInspector.Options(profile: profile, includeProjectRules: true)
        var byFile: [String: [JavaInspection]] = [:]
        let started = ContinuousClock.now
        for await event in inspector.run(files: files, options: options, text: { url in
            try? String(contentsOf: url, encoding: .utf8)
        }) {
            if case .file(let url, let findings) = event {
                byFile[url.lastPathComponent] = findings
            }
        }
        log.line("INSPECT batch \(milliseconds(ContinuousClock.now - started))ms files \(byFile.count)")
        let flowIDs = byFile["FlowFacts.java"]?.map(\.id) ?? []
        let crossIDs = byFile["CrossFileNull.java"]?.map(\.id) ?? []
        let nullDerefs = flowIDs.filter { $0 == "null-dereference" }.count
        let nullableReturns = flowIDs.filter { $0 == "nullable-dereference" }.count
        let redundantChecks = flowIDs.filter { $0 == "redundant-null-check" }.count
        let crossNullable = crossIDs.filter { $0 == "nullable-dereference" }.count
        // viaField is the only certain null. afterCall's refresh() writes a non-null, so a second
        // null-dereference means a call still drops field facts. CrossFileNull.direct dereferences
        // another file's maybe-null return; guarded must not add a second finding.
        let flowOK = nullDerefs == 1 && nullableReturns >= 1 && redundantChecks >= 1
        let crossOK = crossNullable == 1
        log.line("INSPECT cross-file \(flowOK && crossOK ? "PASS" : "FAIL") flow null-dereference \(nullDerefs) nullable-dereference \(nullableReturns) redundant-null-check \(redundantChecks) cross nullable-dereference \(crossNullable)")
        for name in byFile.keys.sorted() {
            let findings = byFile[name] ?? []
            let grouped = Dictionary(grouping: findings, by: { $0.severity.rawValue })
            let summary = grouped.keys.sorted().map { key in "\(key)=\(grouped[key]?.count ?? 0)" }.joined(separator: ",")
            let codes = findings.map(\.id).sorted().joined(separator: ",")
            log.line("INSPECT file \(name) \(summary) [\(codes)]")
        }
        let castRules = JavaInspectionRule.allCases.map(\.code).filter { $0.contains("cast") }
        log.line("INSPECT cast-rules \(castRules.joined(separator: ","))")

        var overridden = profile
        overridden.severities["unused-local-variable"] = JavaInspection.Severity.error.rawValue
        let unusedURL = directory.appendingPathComponent("com/umbra/audit/problems/UnusedLocal.java")
        let overrideOptions = JavaBatchInspector.Options(profile: overridden, includeProjectRules: false)
        for await event in inspector.run(files: [unusedURL], options: overrideOptions, text: { url in
            try? String(contentsOf: url, encoding: .utf8)
        }) {
            if case .file(_, let findings) = event {
                let match = findings.first { $0.id == "unused-local-variable" }
                log.line("INSPECT severity-override unused-local-variable \(match?.severity.rawValue ?? "absent")")
            }
        }

        await jdkBackedInspections(project)
        await quickFixes(project)
    }

    /// The two compiler-shaped rules need a closed hierarchy, which needs the JDK in the index. The files of the
    /// green modules compile, so any finding of these rules there is a false positive.
    private func jdkBackedInspections(_ project: LoadedProject) async {
        let jdkStarted = ContinuousClock.now
        guard let jdkProject = try? await loadProject(fixture: project.fixture, indexRoot: project.paths.root, force: false, includeJDK: true) else {
            log.line("INSPECT jdk-index UNVERIFIED no JDK to index")
            return
        }
        log.line("INSPECT jdk-index load \(milliseconds(ContinuousClock.now - jdkStarted))ms classpathComplete true")
        let problems = project.fixture.appendingPathComponent("problems/src/main/java/com/umbra/audit/problems")
        let inspector = JavaBatchInspector(index: jdkProject.index)
        let wanted: Set<String> = ["missing-return-statement", "unimplemented-abstract-method"]
        let options = JavaBatchInspector.Options(profile: JavaInspectionProfile.standard(), includeProjectRules: false)
        for name in ["MissingReturn.java", "Incomplete.java"] {
            for await event in inspector.run(files: [problems.appendingPathComponent(name)], options: options, text: { try? String(contentsOf: $0, encoding: .utf8) }) {
                if case .file(_, let findings) = event {
                    log.line("INSPECT jdk-index file \(name) [\(findings.map(\.id).filter { wanted.contains($0) }.sorted().joined(separator: ","))]")
                }
            }
        }
        var green: [URL] = []
        for module in ["api", "core", "app"] {
            for source in ["main", "test"] {
                green += javaFiles(under: project.fixture.appendingPathComponent("\(module)/src/\(source)/java"))
            }
        }
        var counts: [String: Int] = [:]
        for await event in inspector.run(files: green, options: options, text: { try? String(contentsOf: $0, encoding: .utf8) }) {
            if case .file(let url, let findings) = event {
                for finding in findings where wanted.contains(finding.id) {
                    counts[finding.id, default: 0] += 1
                    log.line("INSPECT jdk-index FALSE-POSITIVE \(url.lastPathComponent) \(finding.id) \(finding.message)")
                }
            }
        }
        log.line("INSPECT jdk-index sweep files \(green.count) missing-return \(counts["missing-return-statement", default: 0]) unimplemented \(counts["unimplemented-abstract-method", default: 0])")
    }

    private func quickFixes(_ project: LoadedProject) async {
        let provider = JavaCodeActionProvider(index: project.index)
        let cases: [(String, String, (String) -> Bool)] = [
            ("missing-import", "Import", { $0.contains("import com.umbra.audit.api.Widget") }),
            ("unused-local", "Remove variable", { !$0.contains("int unused") }),
        ]
        for item in cases {
            await applyQuickFix(project, provider: provider, marker: item.0, titleHint: item.1, accept: item.2)
        }
        await applyQuickFix(project, provider: provider, fileNamed: "UnusedImport.java", titleHint: "Optimize", accept: { !$0.contains("import com.umbra.audit.api.Widget") })
        // The compiler-shaped fixes come from the inspector's own findings, taken where the squiggle is, on an index
        // that has the JDK (a closed hierarchy is what lets the rules answer at all).
        guard let jdkProject = try? await loadProject(fixture: project.fixture, indexRoot: project.paths.root, force: false, includeJDK: true) else {
            log.line("QUICKFIX compiler-shaped UNVERIFIED no JDK to index")
            return
        }
        let jdkProvider = JavaCodeActionProvider(index: jdkProject.index)
        await applyQuickFix(
            jdkProject, provider: jdkProvider, fileNamed: "MissingReturn.java", titleHint: "return",
            atFinding: "missing-return-statement", accept: { $0.contains("return 0") })
        await applyQuickFix(
            jdkProject, provider: jdkProvider, fileNamed: "Incomplete.java", titleHint: "Implement",
            atFinding: "unimplemented-abstract-method",
            accept: { $0.contains("apply") && $0.contains("@Override") && $0.contains("import com.umbra.audit.api.Widget;") })
    }

    private func applyQuickFix(
        _ project: LoadedProject, provider: JavaCodeActionProvider, marker: String? = nil,
        fileNamed: String? = nil, titleHint: String, atFinding findingCode: String? = nil, accept: (String) -> Bool
    ) async {
        do {
            let url: URL
            let text: String
            let offset: Int
            if let marker {
                let hit = try findCaret(marker, under: project.fixture)
                url = hit.url
                text = hit.text
                offset = hit.offset
            } else if let fileNamed {
                guard let found = javaFiles(under: project.fixture).first(where: { $0.lastPathComponent == fileNamed }) else {
                    throw AuditError("missing \(fileNamed)")
                }
                url = found
                text = try String(contentsOf: url, encoding: .utf8)
                offset = 0
            } else {
                throw AuditError("no target")
            }
            var document = makeDocument(url: url, text: text, utf16Offset: offset)
            let service = JavaInspectionService(index: project.index, idleDelay: .zero)
            await service.analyzeNow(document, force: true)
            let diagnostics = await service.diagnostics(for: document)
            if let findingCode {
                // Alt+Enter on the squiggle: the caret goes where the inspector put the finding.
                guard let finding = diagnostics.first(where: { $0.code == findingCode }) else {
                    log.line("QUICKFIX \(url.lastPathComponent) FAIL the inspector reported no \(findingCode); diagnostics [\(diagnostics.map { $0.code ?? "" }.joined(separator: ","))]")
                    return
                }
                document = makeDocument(url: url, text: text, utf16Offset: finding.range.start.utf16Offset)
            }
            let actions = await provider.codeActions(for: document, at: document.cursor.position, diagnostics: diagnostics)
            let titles = actions.map { $0.title }.joined(separator: " | ")
            guard let action = actions.first(where: { $0.title.localizedCaseInsensitiveContains(titleHint) && !$0.edits.isEmpty }) else {
                log.line("QUICKFIX \(url.lastPathComponent) FAIL no edit matching \(titleHint); actions [\(titles)] diagnostics [\(diagnostics.map { $0.code ?? "" }.joined(separator: ","))]")
                return
            }
            let updated = try WorkspaceEdit.apply(action.edits, to: text)
            let ok = accept(updated)
            log.line("QUICKFIX \(url.lastPathComponent) \(ok ? "PASS" : "FAIL") \(action.title) preview \(updated.replacingOccurrences(of: "\n", with: "\\n").prefix(180))")
        } catch {
            log.line("QUICKFIX FAIL \(error)")
        }
    }

    /// The stored reference graph on the fixture: sync it, then compare the usages of every symbol the fixture declares
    /// with and without it. A mismatch is a wrong answer from the graph.
    private func referenceGraph(_ project: LoadedProject) async {
        let graph = JavaReferenceGraph(paths: JavaIndexPaths(root: project.paths.root.appendingPathComponent("xref-audit")))
        var withGraph = project.environment()
        withGraph.referenceGraph = graph
        let without = project.environment()
        let names = project.nameIndex
        var extracted = 0
        var unstorable = 0
        let syncStart = ContinuousClock.now
        for root in project.roots {
            await graph.attach(roots: project.roots)
            let report = await graph.sync(root: root, environment: without) { identifiers, searchRoots in
                var files = Set<URL>()
                for identifier in identifiers { files.formUnion(await names.candidateFiles(containing: identifier, in: searchRoots)) }
                return Array(files)
            }
            extracted += report.extracted
            unstorable += report.unstorable
        }
        let syncMilliseconds = milliseconds(ContinuousClock.now - syncStart)

        var ids: [JavaSymbolID] = []
        for file in javaFiles(under: project.fixture) {
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            for stub in JavaSourceStubBuilder.build(source: text, url: file).classes { ids += JavaSymbolID.declared(in: stub) }
        }
        func rows(_ usages: [JavaUsage]) -> [String] {
            usages.map { "\($0.url.lastPathComponent):\($0.byteRange.lowerBound)-\($0.byteRange.upperBound) \($0.kind) \($0.confidence)" }
        }
        var mismatches = 0
        var usageCount = 0
        var storedTime = Duration.zero
        var resolvedTime = Duration.zero
        for id in ids {
            var clock = ContinuousClock.now
            let resolved = await JavaUsageSearch.collect(id, candidates: project.candidates(), roots: project.roots, environment: without)
            resolvedTime += ContinuousClock.now - clock
            clock = ContinuousClock.now
            let stored = await JavaUsageSearch.collect(id, candidates: project.candidates(), roots: project.roots, environment: withGraph)
            storedTime += ContinuousClock.now - clock
            usageCount += resolved.count
            if rows(resolved) != rows(stored) {
                mismatches += 1
                log.line("XREF MISMATCH \(id) resolved=\(resolved.count) stored=\(stored.count)")
            }
        }
        let statistics = await graph.statistics()
        log.line("XREF sync \(syncMilliseconds)ms extracted=\(extracted) unstorable=\(unstorable)")
        log.line("XREF compare symbols=\(ids.count) usages=\(usageCount) mismatches=\(mismatches) resolved=\(milliseconds(resolvedTime))ms stored=\(milliseconds(storedTime))ms answers=\(statistics.storedAnswers) fallbacks=\(statistics.fallbacks)")
    }

    private func navigation(_ project: LoadedProject) async {
        let hump = CompletionMatcher.tier("WiCo", in: "WidgetController").map { String($0.rawValue) } ?? "none"
        let miss = CompletionMatcher.tier("WiCo", in: "ApplyShadow").map { String($0.rawValue) } ?? "none"
        log.line("NAV camel WiCo WidgetController \(hump) ApplyShadow \(miss)")
        let provider = JavaStructureProvider()
        if let text = try? String(contentsOf: project.fixture.appendingPathComponent("app/src/main/java/com/umbra/audit/app/WidgetController.java"), encoding: .utf8),
           let roots = await provider.allStructure(for: text) {
            let titles = roots.map { "\($0.title):\($0.children.map(\.title).joined(separator: ","))" }.joined(separator: " ")
            log.line("NAV structure \(titles)")
        }
        do {
            let (_, _, usages, definition) = await prepareProviders(project)
            let declaration = try symbolCaret("processor-apply", under: project.fixture)
            let declarationDocument = makeDocument(url: declaration.url, text: declaration.text, utf16Offset: declaration.offset)
            let implementations = await definition.provide(context: navigationContext(declarationDocument, kind: .implementation))
            let names = implementations?.locations.map { $0.url?.lastPathComponent ?? "?" } ?? []
            log.line("NAV implementations \(names.count) \(names.sorted().joined(separator: ","))")

            let call = try symbolCaret("call-apply", under: project.fixture)
            let callDocument = makeDocument(url: call.url, text: call.text, utf16Offset: call.offset)
            let defined = await definition.provide(context: navigationContext(callDocument, kind: .definition))
            log.line("NAV definition \(defined?.locations.first?.url?.lastPathComponent ?? "none")")
            let typed = await definition.provide(context: navigationContext(callDocument, kind: .typeDefinition))
            log.line("NAV type-definition \(typed?.locations.first?.url?.lastPathComponent ?? "none") \(typed?.locations.first?.displayName ?? "")")
            let usageResult = await usages.provide(context: navigationContext(declarationDocument, kind: .references))
            let locations: [Location] = usageResult?.locations ?? []
            let kinds = Dictionary(grouping: locations, by: { (location: Location) in location.usage?.kindLabel ?? "?" })
            let kindSummary = kinds.keys.sorted().map { "\($0)=\(kinds[$0]?.count ?? 0)" }.joined(separator: ",")
            log.line("NAV usages \(usageResult?.locations.count ?? 0) \(kindSummary)")

            let alpha = try symbolCaret("alpha-apply", under: project.fixture)
            let alphaDocument = makeDocument(url: alpha.url, text: alpha.text, utf16Offset: alpha.offset)
            let superMethod = await definition.provide(context: navigationContext(alphaDocument, kind: .superMethod))
            log.line("NAV super \(superMethod?.locations.first?.url?.lastPathComponent ?? "none")")

            let hierarchy = JavaTypeHierarchyProvider(index: project.index, indexPaths: project.paths)
            if let node = await hierarchy.rootType(named: "com.umbra.audit.api.WidgetProcessor", file: declaration.url) {
                let children = await hierarchy.subtypes(of: node, file: declaration.url)
                log.line("NAV type-hierarchy \(node.displayName) subtypes \(children.map(\.displayName).sorted().joined(separator: ","))")
            } else {
                log.line("NAV type-hierarchy none")
            }
            let calls = JavaCallHierarchyProvider(index: project.index, indexPaths: project.paths, findUsages: usages)
            await calls.setProjectRoots(project.roots)
            if let method = await calls.rootMethod(source: declaration.text, fileURL: declaration.url, utf16Offset: declaration.offset) {
                let callers = await calls.callers(of: method, file: declaration.url)
                log.line("NAV call-hierarchy \(method.displayName) callers \(callers.map(\.displayName).sorted().joined(separator: ","))")
            } else {
                log.line("NAV call-hierarchy none")
            }
        } catch {
            log.line("NAV FAIL \(error)")
        }
    }

    private func refactorings(_ project: LoadedProject) async {
        await scenarioCopy("rename-method", compile: true) { copy in
            let loaded = try await loadProject(fixture: copy, indexRoot: self.work.appendingPathComponent("index-rename"), force: true)
            let (rename, _, _, _) = await prepareProviders(loaded)
            let hit = try symbolCaret("processor-apply", under: copy)
            let document = makeDocument(url: hit.url, text: hit.text, utf16Offset: hit.offset)
            let plan = try await rename.rename(navigationContext(document, kind: .definition), to: "transform")
            let applied = try apply(plan: plan)
            let interfaceText = try String(contentsOf: copy.appendingPathComponent("api/src/main/java/com/umbra/audit/api/WidgetProcessor.java"), encoding: .utf8)
            let shadow = try String(contentsOf: copy.appendingPathComponent("core/src/main/java/com/umbra/audit/core/shadow/ApplyShadow.java"), encoding: .utf8)
            let prose = try String(contentsOf: copy.appendingPathComponent("core/src/main/java/com/umbra/audit/core/shadow/ApplyText.java"), encoding: .utf8)
            let client = try String(contentsOf: copy.appendingPathComponent("app/src/main/java/com/umbra/audit/app/ApplyClient.java"), encoding: .utf8)
            let alpha = try String(contentsOf: copy.appendingPathComponent("core/src/main/java/com/umbra/audit/core/processors/AlphaProcessor.java"), encoding: .utf8)
            let interfaceOK = interfaceText.contains("Widget transform") && !interfaceText.contains("apply(")
            let shadowOK = shadow.contains("int apply")
            let proseOK = prose.contains("return \"apply\"") && prose.contains("apply the widget")
            let clientOK = client.contains("processor.transform")
            let alphaOK = alpha.contains("Widget transform")
            let passed = interfaceOK && shadowOK && proseOK && clientOK && alphaOK
            return "\(passed ? "PASS" : "FAIL") interface \(interfaceOK) shadow \(shadowOK) prose \(proseOK) client \(clientOK) alpha \(alphaOK) \(applied)"
        }
        await scenarioCopy("rename-method-text", compile: true) { copy in
            let loaded = try await loadProject(fixture: copy, indexRoot: self.work.appendingPathComponent("index-rename-text"), force: true)
            let (rename, _, _, _) = await prepareProviders(loaded)
            let hit = try symbolCaret("processor-apply", under: copy)
            let document = makeDocument(url: hit.url, text: hit.text, utf16Offset: hit.offset)
            let plan = try await rename.rename(
                navigationContext(document, kind: .definition), to: "transform", options: RenameOptions(includesTextOccurrences: true)
            )
            if plan.blockingError != nil { return "FAIL \(plan.blockingError ?? "")" }
            let textEntries = plan.entries.filter(\.isTextOccurrence).count
            let applied = try apply(plan: plan)
            let prose = try String(contentsOf: copy.appendingPathComponent("core/src/main/java/com/umbra/audit/core/shadow/ApplyText.java"), encoding: .utf8)
            let shadow = try String(contentsOf: copy.appendingPathComponent("core/src/main/java/com/umbra/audit/core/shadow/ApplyShadow.java"), encoding: .utf8)
            let proseOK = prose.contains("// transform the widget") && prose.contains("return \"transform\"")
            let shadowOK = shadow.contains("int apply")
            return "\(proseOK && shadowOK ? "PASS" : "FAIL") text entries \(textEntries) prose \(proseOK) shadowCode \(shadowOK) \(applied)"
        }
        await scenarioCopy("rename-parameter", compile: true) { copy in
            let loaded = try await loadProject(fixture: copy, indexRoot: self.work.appendingPathComponent("index-parameter"), force: true)
            let (rename, _, _, _) = await prepareProviders(loaded)
            let hit = try symbolCaret("pipeline-item", under: copy)
            let document = makeDocument(url: hit.url, text: hit.text, utf16Offset: hit.offset)
            let plan = try await rename.rename(navigationContext(document, kind: .definition), to: "token")
            let applied = try apply(plan: plan)
            let pipeline = try String(contentsOf: copy.appendingPathComponent("core/src/main/java/com/umbra/audit/core/pipeline/Pipeline.java"), encoding: .utf8)
            let caller = try String(contentsOf: copy.appendingPathComponent("app/src/main/java/com/umbra/audit/app/callers/Caller01.java"), encoding: .utf8)
            // `note` and `announce` keep a parameter named item. Only `stage`'s parameter is renamed.
            let stageRenamed = pipeline.contains("stage/*CARET:pipeline-stage*/(String token")
                && pipeline.contains("token.trim()")
            let othersKept = pipeline.contains("note/*CARET:pipeline-note*/(String item)")
                && pipeline.contains("announce/*CARET:pipeline-announce*/(String item)")
            let passed = stageRenamed && othersKept && caller.contains("stage(\"item-01\")")
            return "\(passed ? "PASS" : "FAIL") stage \(stageRenamed) others \(othersKept) \(applied) caller \(caller.contains("stage(\"item-01\")"))"
        }
        await scenarioCopy("rename-type", compile: true) { copy in
            let loaded = try await loadProject(fixture: copy, indexRoot: self.work.appendingPathComponent("index-type"), force: true)
            let (rename, _, _, _) = await prepareProviders(loaded)
            let hit = try symbolCaret("movable-type", under: copy)
            let document = makeDocument(url: hit.url, text: hit.text, utf16Offset: hit.offset)
            let plan = try await rename.rename(navigationContext(document, kind: .definition), to: "Relocated")
            let applied = try apply(plan: plan)
            let oldFile = copy.appendingPathComponent("core/src/main/java/com/umbra/audit/core/move/Movable.java")
            let newFile = copy.appendingPathComponent("core/src/main/java/com/umbra/audit/core/move/Relocated.java")
            let user = try String(contentsOf: copy.appendingPathComponent("app/src/main/java/com/umbra/audit/app/MovableUser.java"), encoding: .utf8)
            let passed = !FileManager.default.fileExists(atPath: oldFile.path)
                && FileManager.default.fileExists(atPath: newFile.path)
                && user.contains("Relocated")
            return "\(passed ? "PASS" : "FAIL") \(applied) user \(user.replacingOccurrences(of: "\n", with: " "))"
        }
        await scenarioCopy("rename-conflict", compile: false) { copy in
            let shadowURL = copy.appendingPathComponent("core/src/main/java/com/umbra/audit/core/shadow/ApplyShadow.java")
            var shadow = try String(contentsOf: shadowURL, encoding: .utf8)
            shadow = shadow.replacingOccurrences(
                of: "public String note()",
                with: "public int other(int value) { return value; }\n    public String note()"
            )
            try shadow.write(to: shadowURL, atomically: true, encoding: .utf8)
            let loaded = try await loadProject(fixture: copy, indexRoot: self.work.appendingPathComponent("index-conflict"), force: true)
            let (rename, _, _, _) = await prepareProviders(loaded)
            let methodHit = try symbolCaret("shadow-apply", under: copy)
            let methodDocument = makeDocument(url: methodHit.url, text: methodHit.text, utf16Offset: methodHit.offset)
            let methodPlan = try await rename.rename(navigationContext(methodDocument, kind: .definition), to: "other")
            let overloadsURL = copy.appendingPathComponent("core/src/main/java/com/umbra/audit/core/shadow/Overloads.java")
            let overloads = try String(contentsOf: overloadsURL, encoding: .utf8)
            guard let typeRange = overloads.range(of: "class Overloads"),
                  let typeUTF16 = typeRange.lowerBound.samePosition(in: overloads.utf16) else {
                return "FAIL no Overloads type"
            }
            let typeOffset = overloads.utf16.distance(from: overloads.utf16.startIndex, to: typeUTF16) + "class ".utf16.count
            let typeDocument = makeDocument(url: overloadsURL, text: overloads, utf16Offset: typeOffset)
            let typePlan = try await rename.rename(navigationContext(typeDocument, kind: .definition), to: "ApplyShadow")
            let methodWarned = methodPlan.warnings.contains { $0.contains("already declares other") }
            let typeWarned = typePlan.warnings.contains { $0.contains("already exists") } || (typePlan.blockingError?.contains("already exists") ?? false)
            return "\(methodWarned && typeWarned ? "PASS" : "FAIL") method [\(methodPlan.blockingError ?? "") | \(methodPlan.warnings.joined(separator: " | "))] type [\(typePlan.blockingError ?? "") | \(typePlan.warnings.joined(separator: " | "))]"
        }
        await scenarioCopy("extract-method", compile: true) { copy in
            let loaded = try await loadProject(fixture: copy, indexRoot: self.work.appendingPathComponent("index-extract"), force: true)
            let (_, refactoring, _, _) = await prepareProviders(loaded)
            let url = copy.appendingPathComponent("core/src/main/java/com/umbra/audit/core/extract/LongReport.java")
            let text = try String(contentsOf: url, encoding: .utf8)
            let selection = try extractSelection(in: text, name: "report")
            let document = makeDocument(url: url, text: text, utf16Offset: selection.start.utf16Offset, selection: selection)
            let plan = try await refactoring.plan(.extractMethod, context: refactoringContext(document), parameters: ["name": "summarize"])
            if plan.blockingError != nil { return "FAIL \(plan.blockingError ?? "")" }
            let applied = try apply(plan: plan)
            let updated = try String(contentsOf: url, encoding: .utf8)
            let passed = updated.contains("private void summarize") && updated.contains("summarize(builder, widget)")
            return "\(passed ? "PASS" : "FAIL") \(applied)"
        }
        await scenarioCopy("extract-variable", compile: true) { copy in
            let loaded = try await loadProject(fixture: copy, indexRoot: self.work.appendingPathComponent("index-extract-var"), force: true)
            let (_, refactoring, _, _) = await prepareProviders(loaded)
            let url = copy.appendingPathComponent("core/src/main/java/com/umbra/audit/core/inline/InlineSample.java")
            var text = try String(contentsOf: url, encoding: .utf8)
            guard let range = text.range(of: "2 + 3") else { return "FAIL no expression" }
            let start = text.utf16.distance(from: text.utf16.startIndex, to: range.lowerBound.samePosition(in: text.utf16)!)
            let end = text.utf16.distance(from: text.utf16.startIndex, to: range.upperBound.samePosition(in: text.utf16)!)
            let selection = EITextRange(start: position(in: text, utf16Offset: start), end: position(in: text, utf16Offset: end))
            let document = makeDocument(url: url, text: text, utf16Offset: start, selection: selection)
            let plan = try await refactoring.plan(.extractVariable, context: refactoringContext(document), parameters: ["name": "total"])
            if plan.blockingError != nil { return "FAIL \(plan.blockingError ?? "")" }
            let applied = try apply(plan: plan)
            text = try String(contentsOf: url, encoding: .utf8)
            return "\(text.contains("total") ? "PASS" : "FAIL") \(applied)"
        }
        await scenarioCopy("inline", compile: true) { copy in
            let loaded = try await loadProject(fixture: copy, indexRoot: self.work.appendingPathComponent("index-inline"), force: true)
            let (_, refactoring, _, _) = await prepareProviders(loaded)
            let url = copy.appendingPathComponent("core/src/main/java/com/umbra/audit/core/inline/InlineSample.java")
            let text = try String(contentsOf: url, encoding: .utf8)
            let hitOffset = text.utf16.distance(from: text.utf16.startIndex, to: text.range(of: "/*CARET:inline-var*/")!.lowerBound.samePosition(in: text.utf16)!)
            let document = makeDocument(url: url, text: text, utf16Offset: hitOffset)
            let variable = try await refactoring.plan(.inlineVariable, context: refactoringContext(document), parameters: [:])
            var notes = "variable "
            if variable.blockingError != nil {
                notes += "FAIL \(variable.blockingError ?? "")"
            } else {
                notes += try apply(plan: variable)
            }
            let methodHit = try symbolCaret("inline-method", under: copy)
            let methodDocument = makeDocument(url: methodHit.url, text: methodHit.text, utf16Offset: methodHit.offset)
            let method = try await refactoring.plan(.inlineMethod, context: refactoringContext(methodDocument), parameters: [:])
            if method.blockingError != nil {
                notes += " method FAIL \(method.blockingError ?? "")"
            } else {
                notes += " method " + (try apply(plan: method))
            }
            let updated = try String(contentsOf: url, encoding: .utf8)
            return "\(notes) body \(updated.replacingOccurrences(of: "\n", with: " | "))"
        }
        await scenarioCopy("change-signature", compile: true) { copy in
            let loaded = try await loadProject(fixture: copy, indexRoot: self.work.appendingPathComponent("index-signature"), force: true)
            let (_, refactoring, _, _) = await prepareProviders(loaded)
            let hit = try symbolCaret("pipeline-stage", under: copy)
            let document = makeDocument(url: hit.url, text: hit.text, utf16Offset: hit.offset)
            let insert = JavaSignatureChange.json([
                JavaSignatureParameter(oldIndex: 0, type: "String", name: "item"),
                JavaSignatureParameter(oldIndex: nil, type: "int", name: "attempt", callSiteValue: "0")
            ])
            let plan = try await refactoring.plan(.changeSignature, context: refactoringContext(document), parameters: [
                "newName": "stage",
                "parameters": insert
            ])
            if plan.blockingError != nil { return "FAIL \(plan.blockingError ?? "")" }
            let applied = try apply(plan: plan)
            var updated = 0
            var missed: [String] = []
            for index in 1...30 {
                let number = String(format: "%02d", index)
                let caller = try String(contentsOf: copy.appendingPathComponent("app/src/main/java/com/umbra/audit/app/callers/Caller\(number).java"), encoding: .utf8)
                if caller.contains(", 0)") { updated += 1 } else { missed.append(number) }
            }
            // Second change on the edited project: put the new parameter first.
            let reloaded = try await loadProject(fixture: copy, indexRoot: self.work.appendingPathComponent("index-signature-2"), force: true)
            let (_, second, _, _) = await prepareProviders(reloaded)
            let moved = try symbolCaret("pipeline-stage", under: copy)
            let movedDocument = makeDocument(url: moved.url, text: moved.text, utf16Offset: moved.offset)
            let reorder = try await second.plan(.changeSignature, context: refactoringContext(movedDocument), parameters: [
                "newName": "stage",
                "parameters": JavaSignatureChange.json([
                    JavaSignatureParameter(oldIndex: 1, type: "int", name: "attempt"),
                    JavaSignatureParameter(oldIndex: 0, type: "String", name: "item")
                ])
            ])
            var reordered = 0
            if reorder.blockingError == nil {
                _ = try apply(plan: reorder)
                for index in 1...30 {
                    let number = String(format: "%02d", index)
                    let caller = try String(contentsOf: copy.appendingPathComponent("app/src/main/java/com/umbra/audit/app/callers/Caller\(number).java"), encoding: .utf8)
                    if caller.contains("stage(0, \"item-") { reordered += 1 }
                }
            }
            let passed = updated == 30 && reorder.blockingError == nil && reordered == 30
            return "\(passed ? "PASS" : "FAIL") updated \(updated) missed \(missed.joined(separator: ",")) reordered \(reordered) \(applied) reorder [\(reorder.blockingError ?? "applied")]"
        }
        await scenarioCopy("change-signature-header", compile: true) { copy in
            let loaded = try await loadProject(fixture: copy, indexRoot: self.work.appendingPathComponent("index-signature-header"), force: true)
            let (_, refactoring, _, _) = await prepareProviders(loaded)
            let note = try symbolCaret("pipeline-note", under: copy)
            let noteDocument = makeDocument(url: note.url, text: note.text, utf16Offset: note.offset)
            let unchanged = JavaSignatureChange.json([
                JavaSignatureParameter(oldIndex: 0, type: "String", name: "item")
            ])
            let notePlan = try await refactoring.plan(.changeSignature, context: refactoringContext(noteDocument), parameters: [
                "newName": "note",
                "parameters": unchanged,
                "returnType": "Object",
                "visibility": JavaSignatureVisibility.public.rawValue,
                "thrownTypes": JavaSignatureChange.jsonStrings(["RuntimeException"])
            ])
            if notePlan.blockingError != nil { return "FAIL note \(notePlan.blockingError ?? "")" }
            let noteApplied = try apply(plan: notePlan)

            let reloaded = try await loadProject(fixture: copy, indexRoot: self.work.appendingPathComponent("index-signature-header-2"), force: true)
            let (_, second, _, _) = await prepareProviders(reloaded)
            let announce = try symbolCaret("pipeline-announce", under: copy)
            let announceDocument = makeDocument(url: announce.url, text: announce.text, utf16Offset: announce.offset)
            let announcePlan = try await second.plan(.changeSignature, context: refactoringContext(announceDocument), parameters: [
                "newName": "announceNow",
                "parameters": unchanged,
                "returnType": "String",
                "visibility": JavaSignatureVisibility.public.rawValue,
                "thrownTypes": JavaSignatureChange.jsonStrings(["RuntimeException"]),
                "delegate": "true"
            ])
            if announcePlan.blockingError != nil {
                return "FAIL announce \(announcePlan.blockingError ?? "") note \(noteApplied)"
            }
            let announceApplied = try apply(plan: announcePlan)
            let pipeline = try String(contentsOf: copy.appendingPathComponent("core/src/main/java/com/umbra/audit/core/pipeline/Pipeline.java"), encoding: .utf8)
            let noteOK = pipeline.contains("public Object note") && pipeline.contains("note/*CARET:pipeline-note*/(String item) throws RuntimeException")
            let renamedOK = pipeline.contains("announceNow") && pipeline.contains("announceNow/*CARET:pipeline-announce*/(String item) throws RuntimeException")
            let delegateOK = pipeline.contains("String announce(String item) throws RuntimeException") && pipeline.contains("return announceNow(item)")
            let callerOK = pipeline.contains("announce(item);") && pipeline.contains("note(item);")
            let passed = noteOK && renamedOK && delegateOK && callerOK
            return "\(passed ? "PASS" : "FAIL") note \(noteOK) renamed \(renamedOK) delegate \(delegateOK) callers \(callerOK) \(noteApplied) \(announceApplied)"
        }
        await scenarioCopy("extract-interface", compile: true) { copy in
            let appDir = copy.appendingPathComponent("app/src/main/java/com/umbra/audit/app")
            try """
            package com.umbra.audit.app;

            final class CounterUser {
                private WidgetCounter field = new WidgetCounter();

                int total(WidgetCounter counter) {
                    WidgetCounter local = new WidgetCounter();
                    return counter.count() + local.count() + field.count();
                }
            }
            """.write(to: appDir.appendingPathComponent("CounterUser.java"), atomically: true, encoding: .utf8)
            let loaded = try await loadProject(fixture: copy, indexRoot: self.work.appendingPathComponent("index-extract"), force: true)
            let (_, refactoring, _, _) = await prepareProviders(loaded)
            let counterURL = appDir.appendingPathComponent("WidgetCounter.java")
            let text = try String(contentsOf: counterURL, encoding: .utf8)
            guard let range = text.range(of: "WidgetCounter"), let utf16 = range.lowerBound.samePosition(in: text.utf16) else {
                return "FAIL no class"
            }
            let document = makeDocument(url: counterURL, text: text, utf16Offset: text.utf16.distance(from: text.utf16.startIndex, to: utf16))
            let context = refactoringContext(document)
            guard let descriptor = await refactoring.availableRefactorings(context).first(where: { $0.id == .extractInterface }) else {
                return "FAIL not offered"
            }
            var parameters = descriptor.suggestedParameters
            parameters["interfaceName"] = "Counting"
            let plan = try await refactoring.plan(.extractInterface, context: context, parameters: parameters)
            if plan.blockingError != nil { return "FAIL \(plan.blockingError ?? "")" }
            let applied = try apply(plan: plan)
            let interfaceText = (try? String(contentsOf: appDir.appendingPathComponent("Counting.java"), encoding: .utf8)) ?? ""
            let counter = try String(contentsOf: counterURL, encoding: .utf8)
            let user = try String(contentsOf: appDir.appendingPathComponent("CounterUser.java"), encoding: .utf8)
            let interfaceOK = interfaceText.contains("public interface Counting") && interfaceText.contains("int count();")
            let classOK = counter.contains("implements Counting") && counter.contains("@Override")
            let userOK = user.contains("private Counting field") && user.contains("total(Counting counter)") && user.contains("Counting local = new WidgetCounter()")
            return "\(interfaceOK && classOK && userOK ? "PASS" : "FAIL") interface \(interfaceOK) class \(classOK) users \(userOK) \(applied)"
        }
        await scenarioCopy("structural-search", compile: true) { copy in
            let files = JavaStructuralSearch.javaFiles(under: [copy])
            func search(_ pattern: String, _ variables: [JavaStructuralVariable] = []) async throws -> (JavaStructuralSearch.Result, Int) {
                let started = ContinuousClock.now
                let result = try await JavaStructuralSearch.search(JavaStructuralQuery(pattern: pattern, variables: variables), in: files)
                return (result, milliseconds(ContinuousClock.now - started))
            }
            let (calls, callMs) = try await search("$p$.apply($w$)")
            let (loops, loopMs) = try await search(
                "for (int $i$ = 0; $i$ < $n$; $i$++) { $st$; }", [.init(name: "st", minCount: 0, maxCount: nil)]
            )
            let (trims, _) = try await search("$s$.trim()")
            let anyCall = try await search("$o$.$m$($args$)", [.init(name: "args", minCount: 0, maxCount: nil)])
            // A replacement over the copy, which must still compile.
            let query = JavaStructuralQuery(pattern: "$s$.trim()", replacement: "$s$.strip()")
            let plan = try await JavaStructuralSearch.replacementPlan(for: trims.matches, query: query)
            let applied = try apply(plan: plan)
            let pipeline = try String(contentsOf: copy.appendingPathComponent("core/src/main/java/com/umbra/audit/core/pipeline/Pipeline.java"), encoding: .utf8)
            let replacedOK = pipeline.contains("item.strip()") && !pipeline.contains("item.trim()")
            let callFiles = Set(calls.matches.map { $0.url.lastPathComponent })
            // The fixture has two real `trim()` calls, in `Pipeline.java` and `FlowFacts.java`; the check is that
            // those two are the matches, not that there is one.
            let trimFiles = Set(trims.matches.map { $0.url.lastPathComponent })
            let passed = replacedOK && !calls.matches.isEmpty && trimFiles == ["Pipeline.java", "FlowFacts.java"]
            return "\(passed ? "PASS" : "FAIL") files \(files.count) apply-calls \(calls.matches.count) in \(callFiles.count) files (\(callMs) ms) "
                + "loops \(loops.matches.count) (\(loopMs) ms) trims \(trims.matches.count) in \(trimFiles.sorted()) any-call \(anyCall.0.matches.count) (\(anyCall.1) ms) "
                + "replaced \(replacedOK) \(applied)"
        }
        await scenarioCopy("format-wrap", compile: true) { copy in
            let started = ContinuousClock.now
            let plainOptions = JavaFormattingOptions()
            let options = JavaFormattingOptions(wrapping: JavaWrapOptions(rightMargin: 60))
            var files = 0
            var refused = 0
            var changedByLayout = 0
            var changedByWrapping = 0
            var extraLines = 0
            var unstable = 0
            var overlong = 0
            for url in javaFiles(under: copy) {
                let path = url.path
                // `problems` and `probes` are broken on purpose; the formatter refuses them.
                if path.contains("/problems/") || path.contains("/probes/") || path.contains("/.audit-classes/") { continue }
                guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
                files += 1
                guard let plain = JavaFormatter.format(text, options: plainOptions),
                      let wrapped = JavaFormatter.format(text, options: options) else {
                    refused += 1
                    continue
                }
                if plain != text { changedByLayout += 1 }
                if wrapped != plain {
                    changedByWrapping += 1
                    extraLines += wrapped.split(separator: "\n", omittingEmptySubsequences: false).count
                        - plain.split(separator: "\n", omittingEmptySubsequences: false).count
                }
                if JavaFormatter.format(wrapped, options: options) != wrapped { unstable += 1 }
                overlong += wrapped.split(separator: "\n").filter { $0.count > 60 }.count
                try wrapped.write(to: url, atomically: true, encoding: .utf8)
            }
            let passed = unstable == 0 && refused == 0
            return "\(passed ? "PASS" : "FAIL") files \(files) refused \(refused) layout-changed \(changedByLayout) wrapped \(changedByWrapping) "
                + "extra-lines \(extraLines) unstable \(unstable) lines-over-60 \(overlong) in \(milliseconds(ContinuousClock.now - started)) ms"
        }
        await scenarioCopy("move-class", compile: true) { copy in
            let loaded = try await loadProject(fixture: copy, indexRoot: self.work.appendingPathComponent("index-move"), force: true)
            let (_, refactoring, _, _) = await prepareProviders(loaded)
            let hit = try symbolCaret("movable-type", under: copy)
            let document = makeDocument(url: hit.url, text: hit.text, utf16Offset: hit.offset)
            let plan = try await refactoring.plan(.moveClass, context: refactoringContext(document), parameters: [
                "targetPackage": "com.umbra.audit.app",
                "targetRoot": copy.appendingPathComponent("app/src/main/java").path
            ])
            if plan.blockingError != nil { return "FAIL \(plan.blockingError ?? "")" }
            let applied = try apply(plan: plan)
            let moved = copy.appendingPathComponent("app/src/main/java/com/umbra/audit/app/Movable.java")
            let user = try String(contentsOf: copy.appendingPathComponent("app/src/main/java/com/umbra/audit/app/MovableUser.java"), encoding: .utf8)
            let exists = FileManager.default.fileExists(atPath: moved.path)
            let found = javaFiles(under: copy).filter { $0.lastPathComponent == "Movable.java" }.map { $0.path.replacingOccurrences(of: copy.path + "/", with: "") }
            let onlyThere = found == ["app/src/main/java/com/umbra/audit/app/Movable.java"]
            return "\(exists && onlyThere && user.contains("com.umbra.audit.app.Movable") ? "PASS" : "FAIL") exists \(exists) at \(found.joined(separator: ",")) \(applied) user \(user.replacingOccurrences(of: "\n", with: " "))"
        }
        await scenarioCopy("safe-delete", compile: false) { copy in
            let loaded = try await loadProject(fixture: copy, indexRoot: self.work.appendingPathComponent("index-delete"), force: true)
            let (_, refactoring, _, _) = await prepareProviders(loaded)
            let unused = try symbolCaret("safe-unused", under: copy)
            let unusedDocument = makeDocument(url: unused.url, text: unused.text, utf16Offset: unused.offset)
            let unusedPlan = try await refactoring.plan(.safeDelete, context: refactoringContext(unusedDocument), parameters: [:])
            var unusedNote = unusedPlan.blockingError ?? "allowed"
            if unusedPlan.blockingError == nil {
                unusedNote = try apply(plan: unusedPlan)
            }
            let used = try symbolCaret("safe-used", under: copy)
            let usedDocument = makeDocument(url: used.url, text: used.text, utf16Offset: used.offset)
            let usedPlan = try await refactoring.plan(.safeDelete, context: refactoringContext(usedDocument), parameters: [:])
            let usedBlocked = usedPlan.blockingError != nil
            return "\(usedBlocked ? "PASS" : "FAIL") unused [\(unusedNote)] used [\(usedPlan.blockingError ?? "not blocked")]"
        }
    }

    private func scenarioCopy(_ name: String, compile: Bool, _ body: (URL) async throws -> String) async {
        let started = ContinuousClock.now
        let copy = work.appendingPathComponent(name)
        do {
            try copyTree(fixture, to: copy)
            var detail = try await body(copy)
            if compile {
                let compiled = javacModules(copy)
                var extra = "javac \(compiled)"
                if ["rename-method", "rename-method-text", "extract-method", "extract-interface", "structural-search", "format-wrap", "change-signature", "change-signature-header"].contains(name) {
                    extra += " " + gradleTest(copy)
                }
                detail += " " + extra
            }
            log.line("SCENARIO \(name) \(detail) \(milliseconds(ContinuousClock.now - started))ms")
        } catch {
            log.line("SCENARIO \(name) FAIL \(milliseconds(ContinuousClock.now - started))ms \(error)")
        }
    }

    private func gradleTest(_ copy: URL) -> String {
        guard let gradle = which("gradle") else {
            return "gradle MISSING"
        }
        let (status, output) = runProcess(
            gradle,
            arguments: ["test", "--no-daemon", "--tests", "com.umbra.audit.app.WidgetCounterTest.labelsStayStable"],
            directory: copy
        )
        let destination = work.appendingPathComponent("gradle-\(copy.lastPathComponent).log")
        try? output.write(to: destination, atomically: true, encoding: .utf8)
        return "gradle \(status) \(tail(output, lines: 4).replacingOccurrences(of: "\n", with: " | "))"
    }

    private func javacModules(_ copy: URL) -> String {
        guard let javaHome = javaHomePath() else { return "no-jdk" }
        let javac = javaHome.appendingPathComponent("bin/javac").path
        let output = copy.appendingPathComponent(".audit-classes")
        try? FileManager.default.removeItem(at: output)
        try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        var status = "ok"
        for module in ["api", "core", "app"] {
            let sources = javaFiles(under: copy.appendingPathComponent("\(module)/src/main/java"))
            guard !sources.isEmpty else { continue }
            let list = copy.appendingPathComponent(".sources-\(module).txt")
            let listing = sources.map(\.path).joined(separator: "\n")
            try? listing.write(to: list, atomically: true, encoding: .utf8)
            let (code, text) = runProcess(javac, arguments: ["--release", "17", "-encoding", "UTF-8", "-cp", output.path, "-d", output.path, "@\(list.path)"])
            if code != 0 {
                status = "fail \(module) \(tail(text, lines: 6).replacingOccurrences(of: "\n", with: " | "))"
                break
            }
        }
        return status
    }

    private func tests() async {
        guard let gradle = which("gradle") else {
            log.line("SCENARIO failing-test UNVERIFIED gradle not on PATH")
            return
        }
        let started = ContinuousClock.now
        let (failed, failedOutput) = runProcess(
            gradle,
            arguments: ["test", "--no-daemon", "--tests", "com.umbra.audit.app.WidgetCounterTest.countsWidgets"],
            directory: fixture
        )
        try? failedOutput.write(to: work.appendingPathComponent("gradle-failing-test.log"), atomically: true, encoding: .utf8)
        let copy = work.appendingPathComponent("fixed-test")
        do {
            try copyTree(fixture, to: copy)
            let counter = copy.appendingPathComponent("app/src/main/java/com/umbra/audit/app/WidgetCounter.java")
            var text = try String(contentsOf: counter, encoding: .utf8)
            text = text.replacingOccurrences(of: "return 1;", with: "return 2;")
            try text.write(to: counter, atomically: true, encoding: .utf8)
            let plan = GradleTestRetryPlan.granular(
                targets: [GradleTestRetryPlan.Target(task: ":app:test", filter: "com.umbra.audit.app.WidgetCounterTest.countsWidgets")],
                arguments: []
            )
            log.line("TEST retry-plan \(plan.map { "\($0.tasks.joined(separator: " ")) \($0.arguments.joined(separator: " "))" }.joined(separator: "; "))")
            let (passed, passedOutput) = runProcess(
                gradle,
                arguments: [":app:test", "--no-daemon", "--rerun", "--tests", "com.umbra.audit.app.WidgetCounterTest.countsWidgets"],
                directory: copy
            )
            try? passedOutput.write(to: work.appendingPathComponent("gradle-fixed-test.log"), atomically: true, encoding: .utf8)
            let ok = failed != 0 && passed == 0
            log.line("SCENARIO failing-test \(ok ? "PASS" : "FAIL") \(milliseconds(ContinuousClock.now - started))ms first \(failed) after-fix \(passed) gutter UNVERIFIED")
        } catch {
            log.line("SCENARIO failing-test FAIL \(error)")
        }
    }

    private func gitHunks() async {
        let started = ContinuousClock.now
        let directory = work.appendingPathComponent("git-hunks")
        do {
            if FileManager.default.fileExists(atPath: directory.path) {
                try FileManager.default.removeItem(at: directory)
            }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let file = directory.appendingPathComponent("Hunks.txt")
            let original = ["alpha", "KEEP", "beta", "KEEP", "gamma", "KEEP", "delta", "KEEP", "epsilon"].joined(separator: "\n") + "\n"
            try original.write(to: file, atomically: true, encoding: .utf8)
            setenv("GIT_AUTHOR_NAME", "Audit", 1)
            setenv("GIT_AUTHOR_EMAIL", "audit@example.com", 1)
            setenv("GIT_COMMITTER_NAME", "Audit", 1)
            setenv("GIT_COMMITTER_EMAIL", "audit@example.com", 1)
            let repository = try await GitRepository.initialize(at: directory)
            try await repository.stage(paths: ["Hunks.txt"])
            _ = try await repository.commit(message: "base", paths: [], untrackedPaths: [], amend: false)
            let edited = ["ALPHA", "KEEP", "BETA", "KEEP", "GAMMA", "KEEP", "DELTA", "KEEP", "EPSILON"].joined(separator: "\n") + "\n"
            try edited.write(to: file, atomically: true, encoding: .utf8)
            guard var blob = await repository.indexBlobID("Hunks.txt") else {
                log.line("SCENARIO partial-commit FAIL no index blob")
                return
            }
            let patches = [
                "@@ -1,1 +1,1 @@\n-alpha\n+ALPHA\n",
                "@@ -5,1 +5,1 @@\n-gamma\n+GAMMA\n",
            ]
            for patch in patches {
                try await repository.applyHunk(GitHunkApply(relativePath: "Hunks.txt", baseBlobID: blob, patch: patch, reverse: false))
                if let next = await repository.indexBlobID("Hunks.txt") { blob = next }
            }
            let (status, cached) = runProcess("/usr/bin/git", arguments: ["diff", "--cached", "--", "Hunks.txt"], directory: directory)
            let (unstagedStatus, unstaged) = runProcess("/usr/bin/git", arguments: ["diff", "--", "Hunks.txt"], directory: directory)
            let stagedAlpha = cached.contains("+ALPHA")
            let stagedGamma = cached.contains("+GAMMA")
            let stagedBeta = cached.contains("+BETA")
            let unstagedBeta = unstaged.contains("+BETA")
            let passed = status == 0 && unstagedStatus == 0 && stagedAlpha && stagedGamma && !stagedBeta && unstagedBeta
            log.line("SCENARIO partial-commit \(passed ? "PASS" : "FAIL") \(milliseconds(ContinuousClock.now - started))ms stagedAlpha \(stagedAlpha) stagedGamma \(stagedGamma) stagedBeta \(stagedBeta) unstagedBeta \(unstagedBeta)")
            log.line("GIT cached \(cached.replacingOccurrences(of: "\n", with: " | "))")
        } catch {
            log.line("SCENARIO partial-commit FAIL \(milliseconds(ContinuousClock.now - started))ms \(error)")
        }
    }

    private func localHistory() async {
        let started = ContinuousClock.now
        let directory = work.appendingPathComponent("local-history")
        if FileManager.default.fileExists(atPath: directory.path) {
            try? FileManager.default.removeItem(at: directory)
        }
        let store = IDELocalHistoryStore(directory: directory)
        let earlier = Date().addingTimeInterval(-600)
        _ = await store.record(path: "notes.txt", text: "ten minutes ago", source: .save, at: earlier)
        _ = await store.record(path: "notes.txt", text: "just now", source: .save)
        let events = await store.events(forPath: "notes.txt")
        guard let oldest = events.last, let restored = await store.text(of: oldest) else {
            log.line("SCENARIO local-history FAIL no revision")
            return
        }
        let elapsed = milliseconds(ContinuousClock.now - started)
        let passed = restored == "ten minutes ago" && events.count >= 2
        log.line("SCENARIO local-history \(passed ? "PASS" : "FAIL") \(elapsed)ms revisions \(events.count) restored \(restored)")
    }

    private func formatter() async {
        let messy = "public class Mess {\nvoid run() {\nint value = 1;\n}\n}\n"
        let formatted = JavaFormatter.format(messy)
        let broken = JavaFormatter.format("public class Mess { void run( { }\n")
        let longLine = "public class Mess { void run() { int value = 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8 + 9 + 10 + 11 + 12; } }\n"
        let wrapped = JavaFormatter.format(longLine)
        let joined = wrapped.map { $0.components(separatedBy: "\n").count } ?? -1
        log.line("FORMAT messy changed \(formatted != messy) nil \(formatted == nil)")
        if let formatted {
            log.line("FORMAT sample \(formatted.replacingOccurrences(of: "\n", with: "\\n"))")
        }
        log.line("FORMAT broken nil \(broken == nil)")
        log.line("FORMAT long-line newlines \(joined) (whitespace-only formatter does not wrap)")
    }

    private func debug() async {
        let started = ContinuousClock.now
        let jar = audit.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Umbra/Sources/Umbra/Tools/JavaDebugAdapter/build/java-debug-adapter.jar")
        guard FileManager.default.fileExists(atPath: jar.path), let javaHome = javaHomePath() else {
            log.line("SCENARIO debug UNVERIFIED adapter or JDK missing jar \(jar.path)")
            return
        }
        let java = javaHome.appendingPathComponent("bin/java").path
        let javac = javaHome.appendingPathComponent("bin/javac").path
        let directory = work.appendingPathComponent("debug")
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.createDirectory(at: directory.appendingPathComponent("classes"), withIntermediateDirectories: true)
        let source = fixture.appendingPathComponent("debug-sample/PauseHere.java")
        let (compile, compileOutput) = runProcess(javac, arguments: ["--release", "17", "-g", "-d", directory.appendingPathComponent("classes").path, source.path])
        guard compile == 0 else {
            log.line("SCENARIO debug FAIL javac \(tail(compileOutput, lines: 8))")
            return
        }
        let sourceText = (try? String(contentsOf: source, encoding: .utf8)) ?? ""
        let breakLine = (sourceText.components(separatedBy: "\n").firstIndex { $0.contains("// BREAK") } ?? 0) + 1
        let port = 30_000 + Int(getpid() % 10_000)
        let client = DebugClient()
        do {
            try client.start(java: java, jar: jar)
            let launch = try client.request([
                "id": 1, "command": "launch", "java": java,
                "classpath": directory.appendingPathComponent("classes").path,
                "mainClass": "PauseHere", "port": port, "suspend": true,
                "sourceRoots": [source.deletingLastPathComponent().path]
            ], timeout: 20)
            guard launch.contains("\"ok\":true") || launch.contains("\"ok\": true") else {
                log.line("SCENARIO debug FAIL launch \(launch)")
                client.stop()
                return
            }
            _ = try client.request([
                "id": 2, "command": "setBreakpoint", "breakpointId": "b1", "kind": "line",
                "file": source.path, "line": breakLine, "condition": "value == 21", "suspendPolicy": "all"
            ], timeout: 10)
            _ = try client.request(["id": 3, "command": "resume"], timeout: 10)
            guard let stopped = client.waitFor(timeout: 15, where: { $0.contains("\"event\":\"stopped\"") || $0.contains("\"event\": \"stopped\"") }) else {
                log.line("SCENARIO debug FAIL no stop lines \(client.recent().joined(separator: " | "))")
                client.stop()
                return
            }
            let evaluated = try client.request(["id": 4, "command": "evaluate", "expression": "value * 2"], timeout: 10)
            log.line("SCENARIO debug \(evaluated.contains("42") ? "PASS" : "FAIL") \(milliseconds(ContinuousClock.now - started))ms line \(breakLine) stop \(stopped.prefix(240)) eval \(evaluated.prefix(240))")
            client.stop()
        } catch {
            client.stop()
            log.line("SCENARIO debug FAIL \(milliseconds(ContinuousClock.now - started))ms \(error)")
        }
    }

    /// Exception, field and method breakpoints, Smart Step Into and attach, against the bundled adapter.
    private func debugSurfaces() async {
        let started = ContinuousClock.now
        let jar = audit.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Umbra/Sources/Umbra/Tools/JavaDebugAdapter/build/java-debug-adapter.jar")
        guard FileManager.default.fileExists(atPath: jar.path), let javaHome = javaHomePath() else {
            log.line("SCENARIO debug-surfaces UNVERIFIED adapter or JDK missing")
            return
        }
        let java = javaHome.appendingPathComponent("bin/java").path
        let javac = javaHome.appendingPathComponent("bin/javac").path
        let directory = work.appendingPathComponent("debug-surfaces")
        try? FileManager.default.removeItem(at: directory)
        let classes = directory.appendingPathComponent("classes")
        try? FileManager.default.createDirectory(at: classes, withIntermediateDirectories: true)
        let source = fixture.appendingPathComponent("debug-sample/Surfaces.java")
        let (compile, compileOutput) = runProcess(javac, arguments: ["--release", "17", "-g", "-d", classes.path, source.path])
        guard compile == 0 else {
            log.line("SCENARIO debug-surfaces FAIL javac \(tail(compileOutput, lines: 8))")
            return
        }
        let lines = ((try? String(contentsOf: source, encoding: .utf8)) ?? "").components(separatedBy: "\n")
        func line(of marker: String) -> Int { (lines.firstIndex { $0.contains(marker) } ?? 0) + 1 }
        let sourceRoot = source.deletingLastPathComponent().path
        var results: [String] = []

        var sessionsStarted = 0
        func session(_ body: (DebugClient, Int) throws -> Void) throws {
            sessionsStarted += 1
            let sessionPort = 30_000 + Int(getpid() % 1_000) * 5 + sessionsStarted
            let client = DebugClient()
            defer { client.stop() }
            try client.start(java: java, jar: jar)
            let launch = try client.request([
                "id": 1, "command": "launch", "java": java, "classpath": classes.path, "mainClass": "Surfaces",
                "port": sessionPort, "suspend": true, "sourceRoots": [sourceRoot]
            ], timeout: 20)
            guard launch.contains("\"ok\":true") || launch.contains("\"ok\": true") else { throw AuditError("launch \(launch)") }
            try body(client, 2)
        }
        func stop(_ client: DebugClient, nth: Int) throws -> String {
            guard let event = client.waitForNth(nth, timeout: 15, where: { $0.contains("\"event\":\"stopped\"") || $0.contains("\"event\": \"stopped\"") }) else {
                throw AuditError("no stop #\(nth): \(client.recent().joined(separator: " | "))")
            }
            return event
        }
        func has(_ event: String, reason: String, line: Int) -> Bool {
            (event.contains("\"reason\":\"\(reason)\"") || event.contains("\"reason\": \"\(reason)\""))
                && (event.contains("\"line\":\(line)") || event.contains("\"line\": \(line)"))
        }

        do {
            // Field, method and exception breakpoints in one run, in program order.
            try session { client, firstID in
                var id = firstID
                for spec: [String: Any] in [
                    ["breakpointId": "f", "kind": "field", "className": "Surfaces", "fieldName": "counter", "access": false, "modification": true],
                    ["breakpointId": "m", "kind": "method", "className": "Surfaces", "methodName": "twice"],
                    ["breakpointId": "e", "kind": "exception", "className": "java.lang.IllegalStateException", "caught": true, "uncaught": false]
                ] {
                    var request = spec
                    request["id"] = id
                    request["command"] = "setBreakpoint"
                    _ = try client.request(request, timeout: 10)
                    id += 1
                }
                _ = try client.request(["id": id, "command": "resume"], timeout: 10)
                let field = try stop(client, nth: 1)
                results.append("field \(has(field, reason: "watchpoint", line: line(of: "// FIELD")) || field.contains("\"line\":\(line(of: "// FIELD"))") ? "ok" : "FAIL " + field.prefix(160))")
                _ = try client.request(["id": id + 1, "command": "resume"], timeout: 10)
                let method = try stop(client, nth: 2)
                results.append("method \(method.contains("\"reason\":\"method\"") ? "ok" : "FAIL " + method.prefix(160))")
                _ = try client.request(["id": id + 2, "command": "resume"], timeout: 10)
                let exception = try stop(client, nth: 3)
                results.append("exception \(has(exception, reason: "exception", line: line(of: "// THROW")) ? "ok" : "FAIL " + exception.prefix(160))")
            }
            // Smart Step Into the second call of a line.
            try session { client, firstID in
                _ = try client.request(["id": firstID, "command": "setBreakpoint", "breakpointId": "l", "kind": "line", "file": source.path, "line": line(of: "// CALLS")], timeout: 10)
                _ = try client.request(["id": firstID + 1, "command": "resume"], timeout: 10)
                _ = try stop(client, nth: 1)
                _ = try client.request(["id": firstID + 2, "command": "smartStepInto", "methodName": "twice"], timeout: 10)
                let inside = try stop(client, nth: 2)
                results.append("smartStepInto \(inside.contains("\"line\":\(line(of: "return n * 2"))") || inside.contains("\"line\": \(line(of: "return n * 2"))") ? "ok" : "FAIL " + inside.prefix(160))")
            }
        } catch {
            results.append("ERROR \(error)")
        }
        // Attach to a JVM that was started with the agent.
        let port = 31_000 + Int(getpid() % 9_000)
        let target = Process()
        target.executableURL = URL(fileURLWithPath: java)
        target.arguments = ["-agentlib:jdwp=transport=dt_socket,server=y,suspend=y,address=127.0.0.1:\(port)", "-cp", classes.path, "Surfaces"]
        target.standardOutput = FileHandle.nullDevice
        target.standardError = FileHandle.nullDevice
        let client = DebugClient()
        do {
            try target.run()
            try client.start(java: java, jar: jar)
            var attached = ""
            for attempt in 0..<40 {
                attached = try client.request([
                    "id": 100 + attempt, "command": "attach", "port": port, "classpath": classes.path, "sourceRoots": [sourceRoot]
                ], timeout: 10)
                if attached.contains("\"ok\":true") || attached.contains("\"ok\": true") { break }
                Thread.sleep(forTimeInterval: 0.25)
            }
            _ = try client.request(["id": 200, "command": "setBreakpoint", "breakpointId": "a", "kind": "line", "file": source.path, "line": line(of: "// CALLS")], timeout: 10)
            _ = try client.request(["id": 201, "command": "resume"], timeout: 10)
            let event = try stop(client, nth: 1)
            results.append("attach \(event.contains("\"line\":\(line(of: "// CALLS"))") || event.contains("\"line\": \(line(of: "// CALLS"))") ? "ok" : "FAIL " + event.prefix(160))")
        } catch {
            results.append("attach ERROR \(error)")
        }
        client.stop()
        if target.isRunning { target.terminate() }
        let passed = results.count == 5 && results.allSatisfy { $0.hasSuffix(" ok") }
        log.line("SCENARIO debug-surfaces \(passed ? "PASS" : "FAIL") \(milliseconds(ContinuousClock.now - started))ms \(results.joined(separator: "; "))")
    }

    private func responsiveness(_ project: LoadedProject) async {
        let done = OSAllocatedUnfairLock(initialState: false)
        let index = project.index
        let roots = project.roots
        let paths = project.paths
        let started = ContinuousClock.now
        Task {
            let scheduler = JavaIndexScheduler(paths: paths)
            let pairs: [(root: any JavaIndexableRoot, shardURL: URL)] = roots.map { ($0 as URL, paths.projectSourcesShard(for: $0)) }.map {
                (SourceRoot(directory: $0.0), $0.1)
            }
            for await _ in await scheduler.index(pairs, force: true) {}
            _ = index
            done.withLock { $0 = true }
        }
        var maxGap = 0
        var samples = 0
        while !done.withLock({ $0 }) && samples < 400 {
            let tick = ContinuousClock.now
            try? await Task.sleep(for: .milliseconds(5))
            let gap = milliseconds(ContinuousClock.now - tick)
            if gap > maxGap { maxGap = gap }
            samples += 1
        }
        log.line("RESPONSIVENESS index-gap max \(maxGap)ms samples \(samples) wall \(milliseconds(ContinuousClock.now - started))ms")
        let bulk = project.fixture.appendingPathComponent("core/src/main/java/com/umbra/audit/bulk/Bulk001.java")
        if var text = try? String(contentsOf: bulk, encoding: .utf8) {
            text += "\n// touched\n"
            try? text.write(to: bulk, atomically: true, encoding: .utf8)
            let incremental = ContinuousClock.now
            for await event in await project.nameIndex.build(roots: project.roots) {
                if event == .allFinished || String(describing: event).contains("Bulk") {
                    _ = event
                }
            }
            log.line("INDEX incremental-names \(milliseconds(ContinuousClock.now - incremental))ms")
            try? String(contentsOf: bulk, encoding: .utf8).replacingOccurrences(of: "\n// touched\n", with: "\n").write(to: bulk, atomically: true, encoding: .utf8)
        }
        log.line("RESPONSIVENESS ui-freeze UNVERIFIED harness has no AppKit run loop")
    }

    private func staticEvidence() {
        let root = audit.deletingLastPathComponent().deletingLastPathComponent()
        let queries = [
            "structural search|StructuralSearch",
            "plugin API|PluginAPI|exportSettings|importSettings",
            "inlineValueHints",
            "smartStepInto",
            "formatOnSave|format.on.save|reformatOnSave",
            "EditorConfig",
            "rerunFailed|Rerun Failed",
            "three-way|conflictStages",
            "interactiveRebase",
            "KeymapPreset",
        ]
        guard let rg = which("rg") else {
            log.line("STATIC rg MISSING")
            return
        }
        for query in queries {
            let (status, output) = runProcess(rg, arguments: ["-n", "--glob", "*.swift", "--glob", "!audit/intellij/**", "-m", "6", query, root.path])
            let rows = output.split(separator: "\n").prefix(8).joined(separator: " || ")
            log.line("STATIC \(status) \(query) \(rows)")
        }
    }
}

func javaHomePath() -> URL? {
    let (status, output) = runProcess("/usr/libexec/java_home", arguments: [])
    let discovered = output.trimmingCharacters(in: .whitespacesAndNewlines)
    if status == 0, !discovered.isEmpty, FileManager.default.isExecutableFile(atPath: discovered + "/bin/javac") {
        return URL(fileURLWithPath: discovered)
    }
    // SDKMAN JDKs are not registered with java_home on this machine.
    if let env = ProcessInfo.processInfo.environment["JAVA_HOME"],
       FileManager.default.isExecutableFile(atPath: env + "/bin/javac") {
        return URL(fileURLWithPath: env)
    }
    return nil
}

final class DebugClient: @unchecked Sendable {
    private var process: Process?
    private let buffer = LineBuffer()
    private var input: FileHandle?
    private var nextID = 1

    func start(java: String, jar: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: java)
        process.arguments = ["-jar", jar.path]
        let stdin = Pipe()
        let stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        let buffer = self.buffer
        stdout.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if !data.isEmpty { buffer.append(data) }
        }
        try process.run()
        self.process = process
        self.input = stdin.fileHandleForWriting
    }

    func request(_ fields: [String: Any], timeout: TimeInterval) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: fields)
        guard let line = String(data: data, encoding: .utf8), let input else {
            throw AuditError("could not encode debug request")
        }
        let id = fields["id"] as? Int ?? 0
        input.write(Data((line + "\n").utf8))
        guard let reply = buffer.waitFor(timeout: timeout, where: { $0.contains("\"id\":\(id)") || $0.contains("\"id\": \(id)") }) else {
            throw AuditError("no reply id \(id); recent \(buffer.recent().joined(separator: " | "))")
        }
        return reply
    }

    func waitFor(timeout: TimeInterval, where match: (String) -> Bool) -> String? {
        buffer.waitFor(timeout: timeout, where: match)
    }

    func waitForNth(_ n: Int, timeout: TimeInterval, where match: (String) -> Bool) -> String? {
        buffer.waitForNth(n, timeout: timeout, where: match)
    }

    func recent() -> [String] { buffer.recent() }

    func stop() {
        if let input {
            if let data = try? JSONSerialization.data(withJSONObject: ["id": 99, "command": "disconnect"]) {
                input.write(data + Data("\n".utf8))
            }
            try? input.close()
        }
        process?.terminate()
        process = nil
    }
}

final class LineBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = ""
    private var lines: [String] = []

    func append(_ data: Data) {
        guard let text = String(data: data, encoding: .utf8) else { return }
        lock.lock()
        pending.append(text)
        while let range = pending.range(of: "\n") {
            let line = String(pending[..<range.lowerBound])
            pending = String(pending[range.upperBound...])
            if !line.isEmpty { lines.append(line) }
        }
        lock.unlock()
    }

    /// The `n`th line (1-based) that matches, once there are that many.
    func waitForNth(_ n: Int, timeout: TimeInterval, where match: (String) -> Bool) -> String? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            lock.lock()
            let matching = lines.filter(match)
            lock.unlock()
            if matching.count >= n { return matching[n - 1] }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return nil
    }

    func waitFor(timeout: TimeInterval, where match: (String) -> Bool) -> String? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            lock.lock()
            if let found = lines.last(where: match) {
                lock.unlock()
                return found
            }
            lock.unlock()
            Thread.sleep(forTimeInterval: 0.02)
        }
        return nil
    }

    func recent() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return Array(lines.suffix(8))
    }
}
