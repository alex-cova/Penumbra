import Darwin
import Foundation
import GitIntelligence

/// Release timings for the Git workspace's history graph, on a synthetic repository it builds with
/// `git fast-import` (no path argument): first page, pages deep in history, and the whole layout.
///
///     swift run -c release PerfHarness git-graph --commits 100000 [--refs 200] [--open 8]
///                                                [--merge-percent 8] [--samples 5] [--keep]
///
/// It prints numbers and two gate lines, never fails on timing:
/// - `gate_pagination`: a page (`git log --skip`) over 100 ms means each page is a full ordered walk, so
///   fixed-size pages should grow geometrically instead (the Git workspace's history store does).
///   A commit-graph file (`git commit-graph write --reachable`) makes the walk several times cheaper.
/// - `gate_layout`: laying out every commit over one second means `GitGraphLayout` needs an index of
///   the lanes waiting for each commit.
enum GitGraphProfile {
    struct Failure: Error, CustomStringConvertible {
        var description: String
    }

    static let pageSize = 300

    static func run(arguments: [String]) throws {
        let commits = max(100, Int(flagValue("--commits", in: arguments) ?? "") ?? 10_000)
        let refs = max(1, Int(flagValue("--refs", in: arguments) ?? "") ?? 200)
        let mergePercent = min(40, max(1, Int(flagValue("--merge-percent", in: arguments) ?? "") ?? 8))
        let openBranches = max(1, Int(flagValue("--open", in: arguments) ?? "") ?? 8)
        let samples = max(1, Int(flagValue("--samples", in: arguments) ?? "") ?? 5)
        let keep = hasFlag("--keep", in: arguments)

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("git-graph-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { if !keep { try? FileManager.default.removeItem(at: directory) } }

        let generateStart = ContinuousClock.now
        let generated = try generate(commits: commits, refs: refs, mergePercent: mergePercent, open: openBranches, in: directory)
        print("command=git-graph")
        print("commits=\(generated.commits)")
        print("merges=\(generated.merges)")
        print("refs=\(generated.refs)")
        print("generate_ms=\(format(milliseconds(since: generateStart)))")
        if keep { print("repository=\(directory.path)") }

        let report = try blocking { try await measure(in: directory, total: generated.commits, samples: samples) }
        for line in report.lines { print(line) }
    }

    // MARK: - Measuring

    struct Report: Sendable {
        var lines: [String] = []
    }

    private static func measure(in directory: URL, total: Int, samples: Int) async throws -> Report {
        guard let repo = await GitRepository.discover(from: directory) else { throw Failure(description: "not a repository") }
        var report = Report()
        func add(_ key: String, _ value: Double) { report.lines.append("\(key)=\(format(value))") }

        // Warm git's own caches (packed refs, commit-graph reads) the way an open window would have.
        _ = try await repo.log(scope: .all, limit: pageSize)

        var firstPage: [Double] = []
        var firstLayout: [Double] = []
        for _ in 0..<samples {
            let start = ContinuousClock.now
            let page = try await repo.log(scope: .all, limit: pageSize)
            firstPage.append(milliseconds(since: start))
            let layoutStart = ContinuousClock.now
            var layout = GitGraphLayout()
            _ = layout.append(page)
            firstLayout.append(milliseconds(since: layoutStart))
        }
        add("first_page_log_ms", median(firstPage))
        add("first_page_layout_ms", median(firstLayout))

        var deepestMs = 0.0
        for percent in [10, 50, 90] {
            let skip = total * percent / 100
            var times: [Double] = []
            for _ in 0..<samples {
                let start = ContinuousClock.now
                let page = try await repo.log(scope: .all, skip: skip, limit: pageSize)
                times.append(milliseconds(since: start))
                if page.isEmpty { throw Failure(description: "no commits at skip \(skip)") }
            }
            let ms = median(times)
            add("page_\(percent)pct_log_ms", ms)
            deepestMs = ms
        }

        let before = Measurement.residentMemoryBytes()
        let logStart = ContinuousClock.now
        let everything = try await repo.log(scope: .all, limit: total + 1_000)
        let fullLogMs = milliseconds(since: logStart)
        add("full_log_ms", fullLogMs)
        report.lines.append("full_log_commits=\(everything.count)")
        var layout = GitGraphLayout()
        let layoutStart = ContinuousClock.now
        let rows = layout.append(everything)
        let layoutMs = milliseconds(since: layoutStart)
        add("full_layout_ms", layoutMs)
        add("layout_us_per_commit", layoutMs * 1_000 / Double(max(1, everything.count)))
        report.lines.append("max_lanes=\(rows.map(\.laneCount).max() ?? 0)")
        let after = Measurement.residentMemoryBytes()
        add("resident_growth_mb", Double(Int64(after) - Int64(before)) / 1_048_576)

        // Appending page by page must lay out the same rows as one pass.
        var paged = GitGraphLayout()
        var pagedRows: [GitGraphRow] = []
        var index = 0
        let pagedStart = ContinuousClock.now
        while index < everything.count {
            let end = min(index + pageSize, everything.count)
            pagedRows += paged.append(Array(everything[index..<end]))
            index = end
        }
        add("paged_layout_ms", milliseconds(since: pagedStart))
        report.lines.append("paged_matches_whole=\(pagedRows == rows)")

        // Ordered history (`--date-order`) cannot start until git has walked all of it, so a page costs
        // one full walk whatever its size or depth. What matters is how many walks reaching a depth takes.
        let pagesTo90 = Double(total) * 0.9 / Double(pageSize)
        let fixedPagesSeconds = pagesTo90 * deepestMs / 1_000
        report.lines.append("fixed_pages_to_90pct_s=\(format(fixedPagesSeconds))")
        report.lines.append("gate_pagination=\(deepestMs > 100 ? "GROW PAGES (a page is one full walk, \(format(deepestMs)) ms; \(format(pagesTo90)) fixed pages to 90% cost \(format(fixedPagesSeconds)) s against \(format(fullLogMs)) ms for one log)" : "ok")")
        report.lines.append("gate_layout=\(layoutMs > 1_000 ? "INDEX (full layout took \(format(layoutMs)) ms > 1000)" : "ok")")
        return report
    }

    // MARK: - Repository

    struct Generated {
        var commits: Int
        var merges: Int
        var refs: Int
    }

    /// Builds `commits` commits on `main` with up to `--open` side branches alive at once (their commits
    /// interleave with main's, so the graph has parallel lanes), each merged back after a few commits, a
    /// tag every so often, and the first `refs` side branches kept as refs.
    static func generate(commits: Int, refs: Int, mergePercent: Int, open openLimit: Int, in directory: URL) throws -> Generated {
        try git(["init", "-q", "-b", "main"], in: directory)
        var stream = ""
        stream.reserveCapacity(commits * 220)
        var mark = 0
        var emitted = 0
        var merges = 0
        var started = 0
        var time = 1_600_000_000
        var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
        func random(_ bound: Int) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((seed >> 33) % UInt64(bound))
        }
        struct Topic {
            var ref: String
            var tip: Int
            var length: Int
        }
        var open: [Topic] = []
        var mainTip = 0
        var mainHistory: [Int] = []
        let authors = ["Ada", "Grace", "Linus", "Margaret", "Dennis", "Barbara", "Ken", "Edsger", "Niklaus", "Tim", "Guido", "Anders"]
        let tagEvery = max(1, commits / max(1, refs))
        var tags = 0

        func commit(branch: String, from parent: Int? = nil, merge other: Int? = nil, subject: String) -> Int {
            mark += 1
            emitted += 1
            time += 60
            let author = authors[emitted % authors.count]
            let body = "\(subject)\n"
            let file = "f\(emitted % 64).txt"
            let content = "\(emitted)\n"
            stream += "commit refs/heads/\(branch)\nmark :\(mark)\n"
            stream += "author \(author) <\(author.lowercased())@example.com> \(time) +0000\n"
            stream += "committer \(author) <\(author.lowercased())@example.com> \(time) +0000\n"
            stream += "data \(body.utf8.count)\n\(body)"
            if let parent { stream += "from :\(parent)\n" }
            if let other { stream += "merge :\(other)\n" }
            stream += "M 100644 inline \(file)\ndata \(content.utf8.count)\n\(content)\n"
            return mark
        }

        mainTip = commit(branch: "main", subject: "Initial commit")
        mainHistory.append(mainTip)
        while emitted < commits {
            let roll = random(100)
            let pick = open.isEmpty ? 0 : random(open.count)
            if roll < 12, open.count < openLimit, mainHistory.count > 2 {
                // Branch off a recent main commit.
                started += 1
                let slot = open.count
                let ref = started <= refs ? "topic/t\(started)" : "slot/\(slot)-\(started % 7)"
                let base = mainHistory[max(0, mainHistory.count - 1 - random(min(mainHistory.count, 20)))]
                open.append(Topic(ref: ref, tip: commit(branch: ref, from: base, subject: "Start \(ref)"), length: 1))
            } else if roll < 12 + mergePercent, !open.isEmpty, open[pick].length >= 2 {
                let topic = open.remove(at: pick)
                mainTip = commit(branch: "main", merge: topic.tip, subject: "Merge \(topic.ref)")
                mainHistory.append(mainTip)
                merges += 1
            } else if roll < 45, !open.isEmpty {
                open[pick].tip = commit(branch: open[pick].ref, subject: "Work on \(open[pick].ref) \(emitted)")
                open[pick].length += 1
            } else {
                mainTip = commit(branch: "main", subject: "Change \(emitted)")
                mainHistory.append(mainTip)
            }
            if emitted % tagEvery == 0 {
                tags += 1
                stream += "reset refs/tags/v\(emitted)\nfrom :\(mainTip)\n\n"
            }
        }
        // Branches still open at the end stay unmerged, as long-running work does.
        let streamURL = directory.appendingPathComponent("stream.fi")
        try Data(stream.utf8).write(to: streamURL)
        // `fast-import` reads its stream from stdin; it has no input-file option.
        try git(["fast-import", "--quiet", "--date-format=raw"], in: directory, stdin: streamURL)
        try? FileManager.default.removeItem(at: streamURL)
        try git(["reset", "-q", "--hard", "main"], in: directory)
        return Generated(commits: emitted, merges: merges, refs: min(started, refs) + tags)
    }

    @discardableResult
    private static func git(_ arguments: [String], in directory: URL, stdin: URL? = nil) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = arguments
        process.currentDirectoryURL = directory
        // Never inherit the terminal's stdin: a git that waits for input would wait forever.
        process.standardInput = try stdin.map { try FileHandle(forReadingFrom: $0) } ?? FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        guard process.terminationStatus == 0 else {
            throw Failure(description: "git \(arguments.joined(separator: " ")) failed: \(text)")
        }
        return text
    }

    // MARK: - Helpers

    private static func milliseconds(since start: ContinuousClock.Instant) -> Double {
        let elapsed = start.duration(to: .now)
        return Double(elapsed.components.seconds) * 1_000 + Double(elapsed.components.attoseconds) / 1e15
    }

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        return sorted[sorted.count / 2]
    }

    private static func format(_ value: Double) -> String { String(format: "%.1f", value) }

    private final class Box<T>: @unchecked Sendable {
        var result: Result<T, Error>?
    }

    /// Runs async work from the harness's synchronous top level.
    private static func blocking<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) throws -> T {
        let box = Box<T>()
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            do { box.result = .success(try await body()) } catch { box.result = .failure(error) }
            done.signal()
        }
        done.wait()
        return try box.result!.get()
    }
}
