import XCTest
@testable import JavaIntelligence

/// What makes a stored answer safe to serve: it is used only while it is trusted, and every way a file's answers can
/// go stale (its own edit, a change elsewhere that it depends on, an unsaved buffer, a file that stops parsing)
/// leaves it untrusted before anything reads it.
final class JavaReferenceGraphTests: XCTestCase {
    private var fixture: JavaReferenceFixture!
    private var cache: URL!
    private var graph: JavaReferenceGraph!

    override func setUpWithError() throws {
        fixture = try JavaReferenceFixture()
        cache = FileManager.default.temporaryDirectory.appendingPathComponent("xrefs-cache-\(UUID().uuidString)", isDirectory: true)
        graph = JavaReferenceGraph(paths: JavaIndexPaths(root: cache), maxConcurrency: 2)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: cache)
    }

    // MARK: Scaffold

    private let util = "package p;\npublic class Util {\n    public static int twice(int x) { return x * 2; }\n    public static int unused() { return 0; }\n}\n"
    private let user = "package p;\npublic class User {\n    int callerOfTwiceOnly() { return Util.twice(1); }\n}\n"
    private let other = "package p;\npublic class Other {\n    int distinctOtherName() { return 2; }\n}\n"

    private func build(_ files: [(String, String)]) async throws -> JavaReferenceEnvironment {
        for (name, text) in files { try fixture.add(name, text) }
        var environment = try await fixture.build()
        environment.referenceGraph = graph
        return environment
    }

    private func sync(_ environment: JavaReferenceEnvironment) async -> JavaReferenceGraph.SyncReport {
        await graph.attach(roots: [fixture.root])
        return await graph.sync(root: fixture.root, environment: environment) { names, roots in
            var files = Set<URL>()
            for name in names { files.formUnion(await JavaTextScanCandidateSource().candidateFiles(containing: name, in: roots)) }
            return Array(files)
        }
    }

    /// Rewrites a file so its stamp differs even within one timestamp tick.
    private func rewrite(_ name: String, _ text: String) throws {
        try fixture.add(name, text)
        let url = fixture.url(name)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(Double.random(in: 5...50))], ofItemAtPath: url.path)
    }

    private func usages(of id: JavaSymbolID, _ environment: JavaReferenceEnvironment, graph useGraph: Bool) async -> [String] {
        var environment = environment
        if !useGraph { environment.referenceGraph = nil }
        let found = await JavaUsageSearch.collect(id, candidates: JavaTextScanCandidateSource(), roots: [fixture.root], environment: environment)
        return found.map { "\($0.url.lastPathComponent):\($0.byteRange.lowerBound)-\($0.byteRange.upperBound) \($0.kind) \($0.confidence)" }
    }

    private let twice = JavaSymbolID.method(declaringClass: "p.Util", name: "twice", parameterKeys: ["int"])

    // MARK: Using stored answers

    func testSyncStoresEveryCleanFileAndASearchReadsThem() async throws {
        let environment = try await build([("p/Util.java", util), ("p/User.java", user), ("p/Other.java", other)])
        let report = await sync(environment)
        XCTAssertEqual(report.extracted, 3)
        XCTAssertEqual(report.unstorable, 0)
        for name in ["p/Util.java", "p/User.java", "p/Other.java"] {
            let trusted = await graph.isTrusted(fixture.url(name))
            XCTAssertTrue(trusted, name)
        }
        await graph.resetStatistics()
        let stored = await usages(of: twice, environment, graph: true)
        let resolved = await usages(of: twice, environment, graph: false)
        XCTAssertEqual(stored, resolved)
        XCTAssertEqual(stored.count, 2, "the declaration and the call: \(stored)")
        let statistics = await graph.statistics()
        XCTAssertGreaterThan(statistics.storedAnswers, 0, "the search must have read stored answers")
        XCTAssertEqual(statistics.fallbacks, 0)
    }

    func testAWholeProjectOfFeatureDenseFilesGivesTheSameSearchResultsWithAndWithoutTheGraph() async throws {
        let environment = try await build(JavaReferenceGraphParityTests.project)
        _ = await sync(environment)
        var ids: [JavaSymbolID] = []
        for (name, source) in JavaReferenceGraphParityTests.project {
            for stub in JavaSourceStubBuilder.build(source: source, url: fixture.url(name)).classes {
                ids.append(.type(qualifiedName: stub.qualifiedName))
                for method in stub.methods where !method.isConstructor {
                    ids.append(.method(declaringClass: stub.qualifiedName, name: method.name, parameterKeys: JavaTypeKeys.keys(of: method)))
                }
                for field in stub.fields { ids.append(.field(declaringClass: stub.qualifiedName, name: field.name)) }
            }
        }
        await graph.resetStatistics()
        for id in ids {
            let stored = await usages(of: id, environment, graph: true)
            let resolved = await usages(of: id, environment, graph: false)
            XCTAssertEqual(stored, resolved, "\(id)")
        }
        let statistics = await graph.statistics()
        XCTAssertGreaterThan(statistics.storedAnswers, 20)
        XCTAssertEqual(statistics.fallbacks, 0, "every file was trusted")
    }

    func testAFileOutsideTheRootsAndALocalAreAnsweredOnDemand() async throws {
        let environment = try await build([("p/Util.java", util)])
        _ = await sync(environment)
        let stray = FileManager.default.temporaryDirectory.appendingPathComponent("Stray.java")
        let trusted = await graph.isTrusted(stray)
        XCTAssertFalse(trusted)
        let local = await graph.storedUsages(of: .local(file: fixture.url("p/Util.java"), declarationRange: 0..<1), in: fixture.url("p/Util.java")) { nil }
        XCTAssertNil(local, "a local resolves inside one file without the graph")
    }

    func testAnEditorsUnsavedTextIsNeverAnsweredFromTheSavedTextsResults() async throws {
        var environment = try await build([("p/Util.java", util), ("p/User.java", user), ("p/Other.java", other)])
        _ = await sync(environment)
        let unsaved = user + "\nclass Extra { int c() { return Util.twice(3); } }\n"
        environment.openBuffer = { url in url.lastPathComponent == "User.java" ? unsaved : nil }
        let stored = await usages(of: twice, environment, graph: true)
        let resolved = await usages(of: twice, environment, graph: false)
        XCTAssertEqual(stored, resolved)
        XCTAssertEqual(stored.count, 3, "the declaration, the saved call and the call only the editor has: \(stored)")
    }

    func testAnEditorHoldingTheSameTextAsTheDiskStillGetsTheStoredAnswers() async throws {
        var environment = try await build([("p/Util.java", util), ("p/User.java", user)])
        _ = await sync(environment)
        let userText = user, utilText = util
        environment.openBuffer = { url in
            url.lastPathComponent == "User.java" ? userText : (url.lastPathComponent == "Util.java" ? utilText : nil)
        }
        await graph.resetStatistics()
        let stored = await usages(of: twice, environment, graph: true)
        XCTAssertEqual(stored.count, 2)
        let statistics = await graph.statistics()
        XCTAssertGreaterThan(statistics.storedAnswers, 0)
        XCTAssertEqual(statistics.fallbacks, 0, "unchanged text: the hash matches and nothing is resolved again")
    }

    // MARK: Going stale

    func testAnEditIsDistrustedAtOnceWhetherOrNotTheWatcherSaidSo() async throws {
        let environment = try await build([("p/Util.java", util), ("p/User.java", user)])
        _ = await sync(environment)
        try rewrite("p/User.java", user.replacingOccurrences(of: "twice(1)", with: "twice(2)"))
        let unreported = await graph.isTrusted(fixture.url("p/User.java"))
        XCTAssertFalse(unreported, "the stamp no longer matches, even with no event")
        let untouched = await graph.isTrusted(fixture.url("p/Util.java"))
        XCTAssertTrue(untouched)
        await graph.filesChanged([fixture.url("p/Util.java")])
        let reported = await graph.isTrusted(fixture.url("p/Util.java"))
        XCTAssertFalse(reported, "a reported change is distrusted before it is re-extracted")
    }

    func testABodyEditReextractsOnlyThatFile() async throws {
        var environment = try await build([("p/Util.java", util), ("p/User.java", user), ("p/Other.java", other)])
        _ = await sync(environment)
        try rewrite("p/Util.java", util.replacingOccurrences(of: "return x * 2;", with: "return x + x;"))
        await graph.filesChanged([fixture.url("p/Util.java")])
        environment = try await fixture.build()
        environment.referenceGraph = graph
        let report = await sync(environment)
        XCTAssertEqual(report.extracted, 1, "a body edit moves nobody else's answers")
        XCTAssertEqual(report.rounds, 1)
        let results = await usages(of: twice, environment, graph: true)
        let resolved = await usages(of: twice, environment, graph: false)
        XCTAssertEqual(results, resolved)
    }

    func testASurfaceChangeReextractsTheFilesThatMentionWhatChanged() async throws {
        var environment = try await build([("p/Util.java", util), ("p/User.java", user), ("p/Other.java", other)])
        _ = await sync(environment)
        // `twice(int)` becomes `twice(long)`: User calls it, Other does not mention it.
        try rewrite("p/Util.java", util.replacingOccurrences(of: "twice(int x)", with: "twice(long x)"))
        await graph.filesChanged([fixture.url("p/Util.java")])
        environment = try await fixture.build()
        environment.referenceGraph = graph
        let report = await sync(environment)
        XCTAssertEqual(report.extracted, 2, "Util and the User that calls twice; not Other")
        let userTrusted = await graph.isTrusted(fixture.url("p/User.java"))
        XCTAssertTrue(userTrusted)
        let renamed = JavaSymbolID.method(declaringClass: "p.Util", name: "twice", parameterKeys: ["long"])
        let stored = await usages(of: renamed, environment, graph: true)
        let resolved = await usages(of: renamed, environment, graph: false)
        XCTAssertEqual(stored, resolved)
        XCTAssertEqual(stored.count, 2, "the declaration and User's call now bind to the long overload: \(stored)")
    }

    func testAHierarchyChangeReextractsTheWholeRoot() async throws {
        var environment = try await build([("p/Util.java", util), ("p/User.java", user), ("p/Other.java", other)])
        _ = await sync(environment)
        try rewrite("p/Other.java", other.replacingOccurrences(of: "public class Other {", with: "public class Other extends Util {"))
        await graph.filesChanged([fixture.url("p/Other.java")])
        environment = try await fixture.build()
        environment.referenceGraph = graph
        let report = await sync(environment)
        XCTAssertEqual(report.extracted, 3, "a supertype changed: what member names mean below it cannot be bounded by a diff")
    }

    func testAFileThatStopsParsingLosesItsEntryAndGetsItBack() async throws {
        var environment = try await build([("p/Util.java", util), ("p/User.java", user)])
        _ = await sync(environment)
        try rewrite("p/User.java", "package p;\npublic class User {\n    int a() { return Util.twice(1) \n")
        await graph.filesChanged([fixture.url("p/User.java")])
        environment = try await fixture.build()
        environment.referenceGraph = graph
        let broken = await sync(environment)
        XCTAssertEqual(broken.unstorable, 1)
        let trusted = await graph.isTrusted(fixture.url("p/User.java"))
        XCTAssertFalse(trusted, "its old entry must not be served for text that no longer parses")
        let stored = await usages(of: twice, environment, graph: true)
        let resolved = await usages(of: twice, environment, graph: false)
        XCTAssertEqual(stored, resolved, "answered on demand, from whatever tree it gives")

        try rewrite("p/User.java", user)
        await graph.filesChanged([fixture.url("p/User.java")])
        environment = try await fixture.build()
        environment.referenceGraph = graph
        _ = await sync(environment)
        let fixed = await graph.isTrusted(fixture.url("p/User.java"))
        XCTAssertTrue(fixed)
    }

    func testAnOpenBufferWithUnsavedTextIsNotTrusted() async throws {
        let environment = try await build([("p/Util.java", util)])
        _ = await sync(environment)
        await graph.setOverlay(fixture.url("p/Util.java"))
        let open = await graph.isTrusted(fixture.url("p/Util.java"))
        XCTAssertFalse(open)
        await graph.removeOverlay(fixture.url("p/Util.java"))
        let closed = await graph.isTrusted(fixture.url("p/Util.java"))
        XCTAssertTrue(closed, "closed without saving: the file on disk is what was stored")
    }

    func testInvalidatingEverythingDistrustsUntilTheNextSync() async throws {
        let environment = try await build([("p/Util.java", util), ("p/User.java", user)])
        _ = await sync(environment)
        await graph.invalidateAll()
        let stale = await graph.isTrusted(fixture.url("p/Util.java"))
        XCTAssertFalse(stale)
        let report = await sync(environment)
        XCTAssertEqual(report.extracted, 2, "everything is resolved again")
        let fresh = await graph.isTrusted(fixture.url("p/Util.java"))
        XCTAssertTrue(fresh)
    }

    func testADeletedFileLeavesTheGraphAndItsDependentsAreResolvedAgain() async throws {
        var environment = try await build([("p/Util.java", util), ("p/User.java", user), ("p/Other.java", other)])
        _ = await sync(environment)
        let deleted = fixture.url("p/Util.java")
        try fixture.remove("p/Util.java")
        await graph.filesChanged([deleted])
        environment = try await fixture.build()
        environment.referenceGraph = graph
        let report = await sync(environment)
        XCTAssertEqual(report.removed, 1)
        XCTAssertEqual(report.extracted, 1, "User mentioned Util and twice; Other did not")
    }

    func testANewTypeInAFileDoesNotRebuildTheRoot() async throws {
        var environment = try await build([("p/Util.java", util), ("p/User.java", user), ("p/Other.java", other)])
        _ = await sync(environment)
        try rewrite("p/Other.java", other + "class ExtraTypeNobodyMentions extends Util {}\n")
        await graph.filesChanged([fixture.url("p/Other.java")])
        environment = try await fixture.build()
        environment.referenceGraph = graph
        let report = await sync(environment)
        XCTAssertEqual(report.extracted, 1, "only the file that changed: nothing else mentions what it added")
    }

    func testDependentsAreDistrustedTheMomentTheChangeIsReported() async throws {
        let environment = try await build([("p/Util.java", util), ("p/User.java", user), ("p/Other.java", other)])
        _ = await sync(environment)
        try rewrite("p/Util.java", util.replacingOccurrences(of: "twice(int x)", with: "twice(long x)"))
        await graph.filesChanged([fixture.url("p/Util.java")]) { names, roots in
            var files = Set<URL>()
            for name in names { files.formUnion(await JavaTextScanCandidateSource().candidateFiles(containing: name, in: roots)) }
            return Array(files)
        }
        let user = await graph.isTrusted(fixture.url("p/User.java"))
        XCTAssertFalse(user, "User calls twice: its stored answer must not be served while the sync is still to come")
        let other = await graph.isTrusted(fixture.url("p/Other.java"))
        XCTAssertTrue(other, "Other mentions nothing that changed")
    }

    func testAChangedSupertypeDistrustsTheWholeRootAtOnce() async throws {
        let environment = try await build([("p/Util.java", util), ("p/User.java", user), ("p/Other.java", other)])
        _ = await sync(environment)
        try rewrite("p/Other.java", other.replacingOccurrences(of: "public class Other {", with: "public class Other extends Util {"))
        await graph.filesChanged([fixture.url("p/Other.java")])
        for name in ["p/Util.java", "p/User.java"] {
            let trusted = await graph.isTrusted(fixture.url(name))
            XCTAssertFalse(trusted, "\(name): what a member name means below Other moved, which no name list bounds")
        }
    }

    func testDeferredDependentsAreAnsweredOnDemandAndNeverTrustedAfterARestart() async throws {
        graph = JavaReferenceGraph(paths: JavaIndexPaths(root: cache), maxConcurrency: 2, eagerDependentLimit: 0)
        var environment = try await build([("p/Util.java", util), ("p/User.java", user), ("p/Other.java", other)])
        environment.referenceGraph = graph
        _ = await sync(environment)
        try rewrite("p/Util.java", util.replacingOccurrences(of: "twice(int x)", with: "twice(long x)"))
        await graph.filesChanged([fixture.url("p/Util.java")])
        environment = try await fixture.build()
        environment.referenceGraph = graph
        let report = await sync(environment)
        XCTAssertEqual(report.extracted, 1, "only Util: the limit leaves its dependents for later")
        XCTAssertEqual(report.leftDirty, 1)
        let deferred = await graph.isTrusted(fixture.url("p/User.java"))
        XCTAssertFalse(deferred)
        let renamed = JavaSymbolID.method(declaringClass: "p.Util", name: "twice", parameterKeys: ["long"])
        let stored = await usages(of: renamed, environment, graph: true)
        let resolved = await usages(of: renamed, environment, graph: false)
        XCTAssertEqual(stored, resolved, "a deferred file is resolved on demand, so the answer is still right")

        let restarted = JavaReferenceGraph(paths: JavaIndexPaths(root: cache))
        await restarted.attach(roots: [fixture.root])
        let afterRestart = await restarted.isTrusted(fixture.url("p/User.java"))
        XCTAssertFalse(afterRestart, "its old entry matches its stamp but describes a Util that no longer exists: it was not persisted")

        graph = restarted
        environment.referenceGraph = restarted
        let later = await sync(environment)
        XCTAssertEqual(later.extracted, 1)
        let caughtUp = await restarted.isTrusted(fixture.url("p/User.java"))
        XCTAssertTrue(caughtUp)
    }

    // MARK: Persistence

    func testTheShardSurvivesARestartWithoutAnotherSync() async throws {
        let environment = try await build([("p/Util.java", util), ("p/User.java", user)])
        _ = await sync(environment)
        let restarted = JavaReferenceGraph(paths: JavaIndexPaths(root: cache))
        await restarted.attach(roots: [fixture.root])
        let trusted = await restarted.isTrusted(fixture.url("p/User.java"))
        XCTAssertTrue(trusted, "answers come straight from the shard on disk")
        let again = await sync(environment)
        XCTAssertEqual(again.extracted, 0, "nothing changed: nothing is resolved")
        XCTAssertEqual(again.unchanged, 2)
    }

    // MARK: Files that do not parse

    private let redUser = "package p;\npublic class User {\n    int ok() { return Util.twice(1); }\n    int broken() { return Util.twice(2) + ; }\n    int alsoOk() { return Util.twice(3); }\n}\n"

    func testARedFileWithBalancedBracesIsStoredForItsSoundMembers() async throws {
        let environment = try await build([("p/Util.java", util), ("p/User.java", redUser)])
        let extracted = await JavaFileReferenceExtractor.extract(source: redUser, url: fixture.url("p/User.java"), environment: environment)
        let stored = try XCTUnwrap(extracted)
        XCTAssertTrue(stored.isDamaged)
        let broken = (redUser as NSString).range(of: "int broken()")
        let callOffset = redUser.utf8.count - (redUser as NSString).substring(from: broken.location).utf8.count
        XCTAssertTrue(stored.damaged.contains { $0.contains(callOffset) }, "the broken member is the damaged part: \(stored.damaged)")
        let calls = stored.references.filter { $0.symbol.hasPrefix("M|p.Util|twice") }
        XCTAssertEqual(calls.count, 2, "the two sound calls are stored, the one in the broken member is not: \(calls)")
        XCTAssertTrue(calls.allSatisfy { !stored.isDamaged($0.byteRange) })
    }

    func testASearchThroughARedFileEqualsASearchWithoutTheGraph() async throws {
        let environment = try await build([("p/Util.java", util), ("p/User.java", redUser)])
        let report = await sync(environment)
        XCTAssertEqual(report.partial, 1)
        XCTAssertEqual(report.unstorable, 0)
        let trusted = await graph.isTrusted(fixture.url("p/User.java"))
        XCTAssertTrue(trusted)
        await graph.resetStatistics()
        let stored = await usages(of: twice, environment, graph: true)
        let resolved = await usages(of: twice, environment, graph: false)
        XCTAssertEqual(stored, resolved, "stored sound members plus an on-demand pass over the damaged one")
        XCTAssertEqual(stored.filter { $0.hasPrefix("User.java") }.count, 3, "all three calls, including the one in the broken member: \(stored)")
        let statistics = await graph.statistics()
        XCTAssertEqual(statistics.fallbacks, 0)
    }

    func testANameTheDamagedPartDeclaresIsNeverAnsweredFromTheStore() async throws {
        let source = "package p;\npublic class User {\n    int ok() { return twice(1); }\n    int twice(int x) { return x + ; }\n}\n"
        let environment = try await build([("p/Util.java", util), ("p/User.java", source)])
        let extracted = await JavaFileReferenceExtractor.extract(source: source, url: fixture.url("p/User.java"), environment: environment)
        let stored = try XCTUnwrap(extracted)
        let call = (source as NSString).range(of: "twice(1)")
        let callStart = source.utf8.count - (source as NSString).substring(from: call.location).utf8.count
        XCTAssertFalse(stored.references.contains { $0.byteStart == callStart }, "the call may mean the broken declaration")
        XCTAssertTrue(stored.isDamaged(callStart..<(callStart + 5)))
        _ = await sync(environment)
        let own = JavaSymbolID.method(declaringClass: "p.User", name: "twice", parameterKeys: ["int"])
        let withGraph = await usages(of: own, environment, graph: true)
        let without = await usages(of: own, environment, graph: false)
        XCTAssertEqual(withGraph, without)
    }

    func testAFileThatTurnsRedDoesNotReextractTheFilesItDoesNotChange() async throws {
        var environment = try await build([("p/Util.java", util), ("p/User.java", user), ("p/Other.java", other)])
        _ = await sync(environment)
        try rewrite("p/User.java", redUser)
        await graph.filesChanged([fixture.url("p/User.java")])
        environment = try await fixture.build()
        environment.referenceGraph = graph
        let red = await sync(environment)
        XCTAssertEqual(red.partial, 1)
        XCTAssertEqual(red.unstorable, 0)
        XCTAssertEqual(red.extracted, 1, "Util and Other never mention a name User declares")
    }

    func testBracesInCommentsStringsAndTextBlocksDoNotCount() {
        func balanced(_ text: String) -> Bool { JavaTolerantSource.hasBalancedBraces(Array(text.utf8)) }
        XCTAssertTrue(balanced("class A { String s = \"}\"; char c = '{'; /* } */ // {\n }"))
        XCTAssertTrue(balanced("class A { String s = \"\"\"\n } {\n\"\"\"; }"))
        XCTAssertFalse(balanced("class A { void m() { }"))
        XCTAssertFalse(balanced("class A { } }"))
        XCTAssertFalse(balanced("} {"))
    }

    func testAnUnclosedBraceIsNotRepairedByTheParsersGuess() async throws {
        let source = "package p;\npublic class User {\n    int a() { return Util.twice(1)\n    int b() { return 2; }\n}\n"
        try fixture.add("p/User.java", source)
        let environment = try await fixture.build()
        let stored = await JavaFileReferenceExtractor.extract(source: source, url: fixture.url("p/User.java"), environment: environment)
        XCTAssertNil(stored, "which block the last brace closes is exactly what recovery guessed")
    }

    /// Corrupts one statement of each feature-dense file (a token the grammar cannot accept, no brace added or removed),
    /// then compares every symbol's search through the graph with the same search without it.
    func testSearchesThroughRandomlyDamagedFilesEqualSearchesWithoutTheGraph() async throws {
        var generator = SystemRandomNumberGenerator()
        let garbage = [" + ; ", " ) ", " int = ; ", " ] ", " 3 3 ", " . . "]
        var damagedFiles = 0
        var checked = 0
        for round in 0..<Int(ProcessInfo.processInfo.environment["JAVA_RED_ROUNDS"] ?? "6")! {
            let cache = FileManager.default.temporaryDirectory.appendingPathComponent("xrefs-red-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: cache) }
            let fixture = try JavaReferenceFixture()
            let graph = JavaReferenceGraph(paths: JavaIndexPaths(root: cache), maxConcurrency: 2)
            var ids: [JavaSymbolID] = []
            for (name, source) in JavaReferenceGraphParityTests.project {
                var text = source
                // Insert before the first `;` of a random statement line that sits inside a body (keeps braces as they are).
                var lines = text.components(separatedBy: "\n")
                let candidates = lines.indices.filter { lines[$0].hasPrefix("        ") && lines[$0].contains(";") && !lines[$0].contains("{") && !lines[$0].contains("}") }
                if round > 0, let line = candidates.randomElement(using: &generator), let semicolon = lines[line].firstIndex(of: ";") {
                    lines[line].insert(contentsOf: garbage.randomElement(using: &generator)!, at: semicolon)
                    text = lines.joined(separator: "\n")
                }
                try fixture.add(name, text)
                for stub in JavaSourceStubBuilder.build(source: source, url: fixture.url(name)).classes {
                    ids.append(.type(qualifiedName: stub.qualifiedName))
                    for method in stub.methods where !method.isConstructor {
                        ids.append(.method(declaringClass: stub.qualifiedName, name: method.name, parameterKeys: JavaTypeKeys.keys(of: method)))
                    }
                    for field in stub.fields { ids.append(.field(declaringClass: stub.qualifiedName, name: field.name)) }
                }
            }
            var environment = try await fixture.build()
            environment.referenceGraph = graph
            await graph.attach(roots: [fixture.root])
            let report = await graph.sync(root: fixture.root, environment: environment) { names, roots in
                var files = Set<URL>()
                for name in names { files.formUnion(await JavaTextScanCandidateSource().candidateFiles(containing: name, in: roots)) }
                return Array(files)
            }
            damagedFiles += report.partial
            for id in ids {
                var plain = environment
                plain.referenceGraph = nil
                let viaGraph = await JavaUsageSearch.collect(id, candidates: JavaTextScanCandidateSource(), roots: [fixture.root], environment: environment)
                let direct = await JavaUsageSearch.collect(id, candidates: JavaTextScanCandidateSource(), roots: [fixture.root], environment: plain)
                func key(_ usages: [JavaUsage]) -> [String] { usages.map { "\($0.url.lastPathComponent):\($0.byteRange) \($0.kind) \($0.confidence)" } }
                XCTAssertEqual(key(viaGraph), key(direct), "round \(round): \(id)")
                checked += 1
            }
        }
        XCTAssertGreaterThan(checked, 100)
        print("RED-CAMPAIGN damaged files stored: \(damagedFiles), searches compared: \(checked)")
    }
}
