import Foundation
import JavaIntelligence

/// Release-mode cost of the resolved-reference graph (`xrefs.idx`): what extracting every file once costs, what a
/// sync after nothing / a body edit / a surface edit costs, and what a search costs with and without the stored answers.
///
///   swift run -c release PerfHarness java-xref synthetic [--files N]
///   swift run -c release PerfHarness java-xref <java-source-directory>
enum JavaReferenceGraphProfile {
    private static let samples = 5

    static func run(pathOrSynthetic: String, files: Int) throws {
        try runBlocking { try await measure(pathOrSynthetic: pathOrSynthetic, files: files) }
    }

    private static func measure(pathOrSynthetic: String, files: Int) async throws {
        let synthetic = pathOrSynthetic == "synthetic" || pathOrSynthetic == "-"
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("perf-xref-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let root: URL
        if synthetic {
            root = scratch.appendingPathComponent("src", isDirectory: true)
            try writeSynthetic(count: files, in: root)
            note("=== java reference graph (synthetic, \(files) files) ===")
        } else {
            root = URL(fileURLWithPath: pathOrSynthetic)
            note("=== java reference graph (\(root.path)) ===")
        }
        let paths = JavaIndexPaths(root: scratch.appendingPathComponent("cache"))
        paths.ensureDirectoryExists()
        let javaFiles = SourceRoot(directory: root).javaFileURLs()
        guard !javaFiles.isEmpty else { throw XrefProfileFailure(message: "java-xref found no .java files") }

        // The stubs and the name and role indexes, which the graph depends on and a search uses to pick files.
        func buildIndex(force: Bool) async throws -> JavaIndex {
            let shard = paths.projectSourcesShard(for: root)
            for await _ in await JavaIndexScheduler(paths: paths).index([(SourceRoot(directory: root), shard)], force: force) {}
            let index = JavaIndex()
            await index.setSources([.init(precedence: 1, reader: try JavaIndexShardReader(url: shard), shardPath: shard.path)])
            return index
        }
        var clock = DispatchTime.now().uptimeNanoseconds
        func lap() -> Double {
            let now = DispatchTime.now().uptimeNanoseconds
            defer { clock = now }
            return Double(now - clock) / 1e9
        }
        _ = lap()
        var index = try await buildIndex(force: true)
        let indexSeconds = lap()
        let names = JavaNameIndex(paths: paths)
        for await _ in await names.build(roots: [root]) {}
        let roles = JavaRoleIndex(paths: paths)
        for await _ in await roles.build(roots: [root]) {}
        let candidates = JavaIndexedOrScanningCandidates(nameIndex: names, roleIndex: roles)
        note(String(format: "stub + name + role indexes   %8.2f s", indexSeconds + lap()))

        let graph = JavaReferenceGraph(paths: paths, maxConcurrency: max(2, ProcessInfo.processInfo.activeProcessorCount / 2))
        await graph.attach(roots: [root])
        let dependents: @Sendable (Set<String>, [URL]) async -> [URL] = { identifiers, roots in
            var found = Set<URL>()
            for identifier in identifiers { found.formUnion(await names.candidateFiles(containing: identifier, in: roots)) }
            return Array(found)
        }
        func environment(_ index: JavaIndex, graph useGraph: Bool) -> JavaReferenceEnvironment {
            JavaReferenceEnvironment(index: index, cacheRoot: paths.root, referenceGraph: useGraph ? graph : nil)
        }

        // Cold: every file resolved once.
        _ = lap()
        let cold = await graph.sync(root: root, environment: environment(index, graph: true), dependents: dependents)
        let coldSeconds = lap()
        let shardSize = (try? FileManager.default.attributesOfItem(atPath: paths.projectReferenceGraphShard(for: root).path)[.size] as? Int) ?? 0
        note(String(format: "cold extraction             %8.2f s   %d files stored, %d not storable, %.1f ms/file, shard %.1f KB",
                    coldSeconds, cold.extracted, cold.unstorable, coldSeconds * 1000 / Double(max(1, cold.extracted + cold.unstorable)), Double(shardSize) / 1024))

        // Nothing changed.
        var unchanged: [Double] = []
        for _ in 0..<samples {
            _ = lap()
            _ = await graph.sync(root: root, environment: environment(index, graph: true), dependents: dependents)
            unchanged.append(lap())
        }
        note(String(format: "sync, nothing changed       %8.1f ms", median(unchanged) * 1000))

        // A body edit in one file, then a surface edit to a rarely mentioned name, then to a very common one.
        let victim = javaFiles[javaFiles.count / 2]
        let original = try String(contentsOf: victim, encoding: .utf8)
        defer { try? original.write(to: victim, atomically: true, encoding: .utf8) }
        func edit(_ text: String, step: Int) async throws -> (JavaReferenceGraph.SyncReport, Double, Double) {
            try text.write(to: victim, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_800_000_000 + Double(step))], ofItemAtPath: victim.path)
            await graph.filesChanged([victim])
            _ = lap()
            for await _ in await names.build(roots: [root]) {}
            await names.filesChanged([victim])
            index = try await buildIndex(force: true)
            let refresh = lap()
            let report = await graph.sync(root: root, environment: environment(index, graph: true), dependents: dependents)
            return (report, refresh, lap())
        }
        let body = try await edit(original.replacingOccurrences(of: "return", with: "return /* edited */", options: [], range: original.range(of: "return")), step: 1)
        note(String(format: "body edit                   %8.1f ms   re-extracted %d file(s), %d round(s)  (index refresh %.1f ms)", body.2 * 1000, body.0.extracted, body.0.rounds, body.1 * 1000))
        let rare = try await edit(original + "\nclass RareSurfaceMarker { void uniqueNameNobodyMentions() {} }\n", step: 2)
        note(String(format: "surface edit, unique name   %8.1f ms   re-extracted %d file(s), %d round(s)", rare.2 * 1000, rare.0.extracted, rare.0.rounds))
        let common = try await edit(original + "\nclass CommonSurfaceMarker { void run(int shared) {} }\n", step: 3)
        note(String(format: "surface edit, name `run`    %8.1f ms   re-extracted %d file(s), %d round(s)", common.2 * 1000, common.0.extracted, common.0.rounds))
        _ = try await edit(original, step: 4)

        // Searches: a symbol used by a few files and one used by many, resolved on demand and from the graph.
        let target = JavaSymbolID.method(declaringClass: "perf.p0.Type\(javaFiles.count / 3)", name: "op\(javaFiles.count / 3)x1", parameterKeys: ["int"])
        let broad = JavaSymbolID.type(qualifiedName: "perf.p0.Type0")
        // `run` is declared and mentioned by every class, but this one method has a single owner: the name and role
        // indexes cannot narrow it, so a search resolves every file that mentions the name.
        let commonName = JavaSymbolID.method(declaringClass: "perf.p0.Type0", name: "run", parameterKeys: [])
        for (label, id) in [("rare method", target), ("widely used type", broad), ("common name `run`", commonName)] {
            var onDemand: [Double] = []
            var stored: [Double] = []
            var hits = 0
            for _ in 0..<samples {
                _ = lap()
                hits = await JavaUsageSearch.collect(id, candidates: candidates, roots: [root], environment: environment(index, graph: false)).count
                onDemand.append(lap())
                _ = await JavaUsageSearch.collect(id, candidates: candidates, roots: [root], environment: environment(index, graph: true))
                stored.append(lap())
            }
            note(String(format: "search %-20@ on demand %9.1f ms   stored %9.1f ms   (%d usages)", label as NSString, median(onDemand) * 1000, median(stored) * 1000, hits))
        }
        let statistics = await graph.statistics()
        note("graph answers \(statistics.storedAnswers), fell back \(statistics.fallbacks)")
    }

    private static func note(_ text: String) {
        FileHandle.standardError.write("\(text)\n".data(using: .utf8)!)
    }

    private final class Box: @unchecked Sendable { var result: Result<Void, Error>? }

    private static func runBlocking(_ body: @escaping @Sendable () async throws -> Void) throws {
        let box = Box()
        let semaphore = DispatchSemaphore(value: 0)
        Task.detached {
            do {
                try await body()
                box.result = .success(())
            } catch {
                box.result = .failure(error)
            }
            semaphore.signal()
        }
        semaphore.wait()
        try box.result!.get()
    }

    private static func median(_ values: [Double]) -> Double {
        values.sorted()[values.count / 2]
    }

    /// Classes of ~60 lines that call each other through uniquely named methods, plus an interface per ten, so the
    /// graph has real cross-file references and a few widely shared names.
    private static func writeSynthetic(count: Int, in root: URL) throws {
        for number in 0..<count {
            let package = "perf.p\(number / 100)"
            let directory = root.appendingPathComponent(package.replacingOccurrences(of: ".", with: "/"))
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var text = "package \(package);\n\n"
            for other in Set([(number * 7 + 1) % count, (number * 13 + 5) % count, (number * 3 + 2) % count]) {
                text += "import perf.p\(other / 100).Type\(other);\n"
            }
            text += "\npublic class Type\(number) implements Runnable {\n    private int count;\n    private final String name = \"t\(number)\";\n"
            for method in 0..<6 {
                let a = (number * 7 + method + 1) % count
                let b = (number * 13 + method + 5) % count
                text += """

                    public int op\(number)x\(method)(int value) {
                        int total = value + count;
                        total += Type\(a).op\(a)x\((method + 1) % 6)(total);
                        if (total > \(method)) {
                            total -= Type\(b).op\(b)x\(method % 6)(value);
                        }
                        count = total;
                        return total + name.length();
                    }

                """
            }
            text += "\n    @Override public void run() { count++; }\n}\n"
            try text.write(to: directory.appendingPathComponent("Type\(number).java"), atomically: true, encoding: .utf8)
        }
    }
}

private struct XrefProfileFailure: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}
