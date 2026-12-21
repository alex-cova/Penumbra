import Foundation

// PerfHarness: headless benchmark CLI for the large-file performance audit in PERFORMANCE_AUDIT.md.
// Generate synthetic fixtures first with Tools/PerfHarness/generate_fixtures.py, then run e.g.:
//
//   swift run -c release PerfHarness open Fixtures/short_lines_500mb.txt
//   swift run -c release PerfHarness scroll Fixtures/short_lines_500mb.txt --frames 60
//   swift run -c release PerfHarness keystroke Fixtures/short_lines_500mb.txt --at middle
//   swift run -c release PerfHarness goto Fixtures/short_lines_500mb.txt --percent 50
//   swift run -c release PerfHarness search Fixtures/short_lines_500mb.txt --pattern needle --regex
//   swift run -c release PerfHarness save Fixtures/short_lines_500mb.txt
//
// Always run with `-c release` — debug builds of tree-sitter/CoreText-heavy code are not representative.
// Add `--highlighted` to route through TreeSitterLanguage.markdown instead of plain text.
// Add `--lang <id>` (e.g. javascript, json, html) to highlight with a bundled PenumbraLanguages
// grammar instead of markdown — useful for isolating a single-layer language (no injected child
// layers) from markdown's per-paragraph markdown_inline injection.
// Add `--deferred` to skip eager parse in TextViewState (first paint without a syntax tree).
// Add `--viewport` to parse only the visible window (SyntaxParsePolicy.viewport).
// Add `--chunked` on `open` to load via TextViewState.load with FileHandle reads.
// Add `--mmap` on `open` to load via TextViewState.load with MAP_PRIVATE ingest.
// Output is CSV on stdout (one row per metric); progress/timing narration goes to stderr.

func printUsageAndExit() -> Never {
    FileHandle.standardError.write("""
    Usage: PerfHarness <command> <path> [options]
    Commands:
      open <path> [--highlighted] [--deferred] [--viewport] [--chunked] [--mmap]
      scroll <path> [--frames N] [--highlighted] [--deferred]
      keystroke <path> --at start|middle|end [--samples N] [--highlighted] [--deferred] [--metal]
      keystroke-budget <path> [--samples N] [--metal] [--lang java]
      occurrence-keystroke <path> --at start|middle|end [--samples N] [--highlighted] [--deferred] [--metal]
      goto <path> --percent N [--highlighted] [--deferred]
      search <path> --pattern TEXT [--regex] [--highlighted] [--deferred]
      save <path> [--highlighted] [--deferred]
      scroll-frames <path|synthetic> [--frames N] [--baseline baseline.csv]
      snapshot-metal <path|synthetic> [--out DIR] [--discrete-atlas]
      typeset-long synthetic [--samples N]
      index-parse <path|synthetic> [--lang java] [--lines N] [--samples N]
      metal-waits <path|synthetic> [--theme ID] [--lines N] [--frames N] [--no-deferred] [--discrete-atlas]
      java-inlay synthetic [--lines N] [--samples N]
      java-completion synthetic [--jars N] [--large-methods N] [--large-per-class N] [--unicode]
      java-anonymous synthetic [--samples N] [--edits N]
      java-name-index <java-source-directory|synthetic> [--files N]
      java-xref <java-source-directory|synthetic> [--files N]
      spring synthetic [--beans N] [--config-lines N] [--jar spring-boot-autoconfigure.jar]
      spring-endpoints synthetic [--endpoints N] [--modules M]
      java-members <java-source-directory>
      java-inheritors synthetic [--files N]
      java-stub-reuse synthetic [--samples N]
      java-parse-edit synthetic [--samples N] [--per-class N]
      java-allocations synthetic [--samples N]
      java-completion-latency (synthetic [--lines N] [--per-class N] [--unicode] | project <name> [--files N]) [--samples N] [--timelines] [--stalls] [--no-minimap]
      java-completion-latency save (synthetic [--files N] [--modules N] [--jars N] [--large-lines N] | project <name>) [--saves N] [--syntax-error] [--unchanged]
      java-inspections <path|synthetic> [--lines N] [--samples N] [--jdk]
      java-diagnostics (survival|latency|typing) <path|synthetic> [--lines N] [--samples N]
      java-analysis-server <path|synthetic> [--lines N] [--samples N]
      java-scope-tree <path|synthetic> [--lines N] [--samples N]
      java-goto-definition synthetic [--lines N] [--samples N]
      java-profile-import synthetic [--samples N] [--depth N] [--stacks N]
      java-coverage-bands synthetic [--lines N]
      heap-dump-census <file.hprof> [--threads N]
      heap-dump-index <file.hprof> [--into DIR] [--keep]
      heap-dump-reports <file.hprof> [--into DIR]
      heap-dump-gunzip <file.hprof.gz> [--into DIR]
      swift-syntax-parse <path|synthetic> [--lines N] [--samples N]
      swift-index <path|synthetic> [--files N]
      swift-completion <path|synthetic> [--files N] [--lines N]
      ts-index <path|synthetic> [--files N]
      ts-completion <path|synthetic> [--files N] [--lines N]
      edit-matrix [--sizes 1000,10000,50000,120000] [--samples N] [--ops type,delete,indent,scroll,jump,structsel,highlight,present] [--panes N] [--pause-ms N]
      enter-session <path|synthetic> [--theme ID] [--lines N] [--samples N] [--hold-seconds S] [--enter-only] [--diagnostics N]
      markdown-preview <path|synthetic> [--sections N] [--samples N]
      multicaret synthetic [--lines N] [--samples N] [--carets 1,10,100,1000,10000] [--ops type,backspace,enter,undo]
      git-graph [--commits N] [--refs N] [--open N] [--merge-percent N] [--samples N] [--keep]

    scroll-frames and snapshot-metal host an NSWindow and drive the Metal path; they are
    manual / nightly (print numbers, never fail on frame time). Use `synthetic` for a
    built-in wrapping-off ~50k-character line fixture.

    """.data(using: .utf8)!)
    exit(1)
}

func flagValue(_ name: String, in args: [String]) -> String? {
    guard let index = args.firstIndex(of: name), index + 1 < args.count else { return nil }
    return args[index + 1]
}

func hasFlag(_ name: String, in args: [String]) -> Bool {
    args.contains(name)
}

let arguments = Array(CommandLine.arguments.dropFirst())
if let command = arguments.first, command == "hex-scroll" || command == "hex-search" {
    do {
        try HexPerf.run(command: command, arguments: Array(arguments.dropFirst()))
    } catch {
        FileHandle.standardError.write("hex-perf: \(error)\n".data(using: .utf8)!)
        exit(1)
    }
    exit(0)
}
if let command = arguments.first, command == "edit-matrix" {
    // Flags only; it builds its own synthetic documents.
    MainActor.assumeIsolated { EditMatrixProfile.run(arguments: Array(arguments.dropFirst())) }
    exit(0)
}
if let command = arguments.first, command == "git-graph" {
    // No path: it builds its own repository.
    do {
        try GitGraphProfile.run(arguments: Array(arguments.dropFirst()))
    } catch {
        FileHandle.standardError.write("git-graph: \(error)\n".data(using: .utf8)!)
        exit(1)
    }
    exit(0)
}
if let command = arguments.first, command == "java-completion-latency" {
    // Its second word is a mode (`synthetic` or `project <name>`), not a path.
    do {
        try MainActor.assumeIsolated { try CompletionLatencyProfile.run(arguments: Array(arguments.dropFirst())) }
    } catch {
        FileHandle.standardError.write("java-completion-latency: \(error)\n".data(using: .utf8)!)
        exit(1)
    }
    exit(0)
}
guard arguments.count >= 2 else { printUsageAndExit() }

let command = arguments[0]
let path = arguments[1]
let rest = Array(arguments.dropFirst(2))
let options = Commands.Options(
    highlighted: hasFlag("--highlighted", in: rest),
    deferred: hasFlag("--deferred", in: rest),
    chunked: hasFlag("--chunked", in: rest),
    mmap: hasFlag("--mmap", in: rest),
    viewport: hasFlag("--viewport", in: rest),
    metal: hasFlag("--metal", in: rest),
    language: flagValue("--lang", in: rest)
)

let allowsSyntheticPath = command == "scroll-frames" || command == "metal-waits" || command == "typeset-long" || command == "index-parse" || command == "snapshot-metal" || command == "java-completion" || command == "java-inspections" || command == "java-reinspection" || command == "java-analysis-server" || command == "java-scope-tree" || command == "java-goto-definition" || command == "swift-syntax-parse"
    || command == "inlay-cycles" || command == "java-inlay" || command == "java-profile-import" || command == "java-coverage-bands" || command == "java-platform-release"
    || command == "enter-session" || command == "multicaret" || command == "markdown-preview" || command == "java-name-index" || command == "java-xref" || command == "java-inheritors" || command == "java-stub-reuse" || command == "java-parse-edit" || command == "java-allocations" || command == "java-anonymous"
    || command == "spring" || command == "spring-endpoints" || command == "swift-index" || command == "swift-completion" || command == "ts-index" || command == "ts-completion"
let usesSynthetic = allowsSyntheticPath && (path == "synthetic" || path == "-")
guard usesSynthetic || command == "java-diagnostics" || FileManager.default.fileExists(atPath: path) else {
    FileHandle.standardError.write("File not found: \(path)\n".data(using: .utf8)!)
    exit(1)
}

do {
    switch command {
    case "scroll-frames":
        let frames = Int(flagValue("--frames", in: rest) ?? "") ?? 120
        MetalCommands.scrollFrames(pathOrSynthetic: path, frames: frames, baselinePath: flagValue("--baseline", in: rest))
    case "index-parse":
        IndexingParseProfile.run(
            pathOrSynthetic: path,
            language: flagValue("--lang", in: rest) ?? "java",
            lines: Int(flagValue("--lines", in: rest) ?? "") ?? 5_000,
            samples: Int(flagValue("--samples", in: rest) ?? "") ?? 7
        )
    case "typeset-long":
        TypesetProfile.run(samples: Int(flagValue("--samples", in: rest) ?? "") ?? 9)
    case "metal-waits":
        MetalWaitsProfile.run(
            pathOrSynthetic: path,
            lines: Int(flagValue("--lines", in: rest) ?? "") ?? 20_000,
            frames: Int(flagValue("--frames", in: rest) ?? "") ?? 240,
            deferredPresent: !hasFlag("--no-deferred", in: rest),
            discreteAtlas: hasFlag("--discrete-atlas", in: rest),
            themeID: flagValue("--theme", in: rest)
        )
    case "snapshot-metal":
        MetalCommands.snapshotMetal(pathOrSynthetic: path, outputDir: flagValue("--out", in: rest), discreteAtlas: hasFlag("--discrete-atlas", in: rest))
    case "java-completion":
        try JavaCompletionProfile.run(jars: Int(flagValue("--jars", in: rest) ?? "") ?? 0, largeMethods: Int(flagValue("--large-methods", in: rest) ?? "") ?? 1_000, largePerClass: Int(flagValue("--large-per-class", in: rest) ?? "") ?? 0, unicode: hasFlag("--unicode", in: rest))
    case "java-allocations":
        try JavaAllocationProfile.run(samples: Int(flagValue("--samples", in: rest) ?? "") ?? 8)
    case "java-parse-edit":
        JavaParseEditProfile.run(samples: Int(flagValue("--samples", in: rest) ?? "") ?? 15, perClass: Int(flagValue("--per-class", in: rest) ?? "") ?? 0)
    case "java-stub-reuse":
        JavaStubReuseProfile.run(samples: Int(flagValue("--samples", in: rest) ?? "") ?? 20)
    case "java-inheritors":
        try JavaInheritorsProfile.run(files: Int(flagValue("--files", in: rest) ?? "") ?? 5_000)
    case "spring":
        try SpringProfile.run(
            beans: Int(flagValue("--beans", in: rest) ?? "") ?? 1_500,
            configLines: Int(flagValue("--config-lines", in: rest) ?? "") ?? 500,
            bootJar: flagValue("--jar", in: rest))
    case "spring-endpoints":
        try SpringEndpointProfile.run(
            endpoints: Int(flagValue("--endpoints", in: rest) ?? "") ?? 1_000,
            modules: Int(flagValue("--modules", in: rest) ?? "") ?? 1)
    case "java-xref":
        try JavaReferenceGraphProfile.run(
            pathOrSynthetic: path,
            files: Int(flagValue("--files", in: rest) ?? "") ?? 1_000
        )
    case "java-name-index":
        try JavaNameIndexProfile.run(
            pathOrSynthetic: path,
            files: Int(flagValue("--files", in: rest) ?? "") ?? 5_000
        )
    case "java-platform-release":
        try JavaPlatformReleaseProfile.run(
            releases: (flagValue("--releases", in: rest) ?? "8,11,17").split(separator: ",").compactMap { Int($0) }
        )
    case "java-reinspection":
        try JavaReinspectionProfile.run(
            files: Int(flagValue("--files", in: rest) ?? "") ?? 5,
            lines: Int(flagValue("--lines", in: rest) ?? "") ?? 2_000
        )
    case "java-inspections":
        try JavaInspectionsProfile.run(
            pathOrSynthetic: path,
            lines: Int(flagValue("--lines", in: rest) ?? "") ?? 20_000,
            samples: Int(flagValue("--samples", in: rest) ?? "") ?? 5,
            jdk: hasFlag("--jdk", in: rest)
        )
    case "java-diagnostics":
        // Mode-first shape: `java-diagnostics survival synthetic --lines 2000`.
        let mode = path
        let target = rest.first ?? "synthetic"
        let modeRest = Array(rest.dropFirst())
        switch mode {
        case "survival":
            try JavaDiagnosticsProfile.runSurvival(
                pathOrSynthetic: target,
                lines: Int(flagValue("--lines", in: modeRest) ?? "") ?? 2_000
            )
        case "latency":
            try JavaDiagnosticsProfile.runLatency(
                pathOrSynthetic: target,
                lines: Int(flagValue("--lines", in: modeRest) ?? "") ?? 2_000,
                samples: Int(flagValue("--samples", in: modeRest) ?? "") ?? 5
            )
        case "typing":
            try JavaDiagnosticsProfile.runTyping(
                pathOrSynthetic: target,
                lines: Int(flagValue("--lines", in: modeRest) ?? "") ?? 2_000
            )
        default:
            FileHandle.standardError.write(
                "java-diagnostics modes: survival, latency, typing\n".data(using: .utf8)!)
            exit(1)
        }
    case "java-analysis-server":
        try JavaAnalysisServerProfile.run(
            pathOrSynthetic: path,
            lines: Int(flagValue("--lines", in: rest) ?? "") ?? 2_000,
            samples: Int(flagValue("--samples", in: rest) ?? "") ?? 5
        )
    case "java-goto-definition":
        try JavaGoToDefinitionProfile.run(
            lines: Int(flagValue("--lines", in: rest) ?? "") ?? 3_000,
            samples: Int(flagValue("--samples", in: rest) ?? "") ?? 7
        )
    case "java-anonymous":
        try JavaAnonymousProfile.run(
            samples: Int(flagValue("--samples", in: rest) ?? "") ?? 15,
            edits: Int(flagValue("--edits", in: rest) ?? "") ?? 200
        )
    case "java-scope-tree":
        try JavaScopeTreeProfile.run(
            pathOrSynthetic: path,
            lines: Int(flagValue("--lines", in: rest) ?? "") ?? 2_000,
            samples: Int(flagValue("--samples", in: rest) ?? "") ?? 5
        )
    case "swift-syntax-parse":
        try SwiftSyntaxProfile.run(
            pathOrSynthetic: path,
            lines: Int(flagValue("--lines", in: rest) ?? "") ?? 2_000,
            samples: Int(flagValue("--samples", in: rest) ?? "") ?? 9
        )
    case "inlay-cycles":
        let lines = Int(flagValue("--lines", in: rest) ?? "") ?? 20_000
        let cycles = Int(flagValue("--cycles", in: rest) ?? "") ?? 50
        MainActor.assumeIsolated {
            InlayCyclesProfile.run(lines: lines, cycles: max(cycles, 2))
        }
    case "java-inlay":
        JavaInlayProfile.run(
            lines: Int(flagValue("--lines", in: rest) ?? "") ?? 5_000,
            samples: Int(flagValue("--samples", in: rest) ?? "") ?? 50
        )
    case "java-profile-import":
        JavaInstrumentationProfile.runProfileImport(
            samples: Int(flagValue("--samples", in: rest) ?? "") ?? 60_000,
            depth: Int(flagValue("--depth", in: rest) ?? "") ?? 128,
            stacks: Int(flagValue("--stacks", in: rest) ?? "") ?? 2_000
        )
    case "heap-dump-gunzip":
        try HeapDumpProfile.runGunzip(path: path, into: flagValue("--into", in: rest))
    case "heap-dump-reports":
        try HeapDumpProfile.runReports(path: path, into: flagValue("--into", in: rest))
    case "heap-dump-index":
        try HeapDumpProfile.runIndex(path: path, into: flagValue("--into", in: rest), keep: hasFlag("--keep", in: rest))
    case "heap-dump-census":
        try HeapDumpProfile.run(path: path, threads: Int(flagValue("--threads", in: rest) ?? ""))
    case "java-coverage-bands":
        try JavaInstrumentationProfile.runCoverageBands(lines: Int(flagValue("--lines", in: rest) ?? "") ?? 20_000)
    case "java-members":
        JavaMembersProfile.run(root: path)
    case "swift-index", "ts-index", "swift-completion", "ts-completion":
        let language: LanguageIndexProfile.Language = command.hasPrefix("swift") ? .swift : .typescript
        let mode: LanguageIndexProfile.Mode = command.hasSuffix("index") ? .index : .completion
        try LanguageIndexProfile.run(
            language: language,
            mode: mode,
            pathOrSynthetic: path,
            files: Int(flagValue("--files", in: rest) ?? "") ?? 1_000,
            lines: Int(flagValue("--lines", in: rest) ?? "") ?? 5_000
        )
    case "multicaret":
        let lines = Int(flagValue("--lines", in: rest) ?? "") ?? 20_000
        let samples = Int(flagValue("--samples", in: rest) ?? "") ?? 15
        let counts = (flagValue("--carets", in: rest) ?? "1,10,100,1000,10000").split(separator: ",").compactMap { Int($0) }
        MainActor.assumeIsolated {
            let operations = Set((flagValue("--ops", in: rest) ?? "type,backspace,enter,undo").split(separator: ",").map(String.init))
            MultiCaretProfile.run(lines: lines, samples: samples, caretCounts: counts, operations: operations)
        }
    case "enter-session":
        let lines = Int(flagValue("--lines", in: rest) ?? "") ?? 120_000
        let samples = Int(flagValue("--samples", in: rest) ?? "") ?? 15
        MainActor.assumeIsolated {
            EnterSessionProfile.run(pathOrSynthetic: path, lines: lines, samples: samples,
                                    holdSeconds: Double(flagValue("--hold-seconds", in: rest) ?? "") ?? 0,
                                    enterOnly: rest.contains("--enter-only"),
                                    diagnostics: Int(flagValue("--diagnostics", in: rest) ?? "") ?? 0,
                                    themeID: flagValue("--theme", in: rest))
        }
    case "markdown-preview":
        let sections = Int(flagValue("--sections", in: rest) ?? "") ?? 200
        let samples = Int(flagValue("--samples", in: rest) ?? "") ?? 5
        MainActor.assumeIsolated {
            MarkdownPreviewProfile.run(pathOrSynthetic: path, sections: sections, samples: samples)
        }
    case "open":
        try Commands.open(path: path, options: options)
    case "scroll":
        let frames = Int(flagValue("--frames", in: rest) ?? "") ?? 30
        try Commands.scroll(path: path, frames: frames, options: options)
    case "keystroke":
        guard let raw = flagValue("--at", in: rest), let position = Commands.Position(rawValue: raw) else {
            FileHandle.standardError.write("keystroke requires --at start|middle|end\n".data(using: .utf8)!)
            exit(1)
        }
        try Commands.keystroke(
            path: path,
            position: position,
            options: options,
            samples: Int(flagValue("--samples", in: rest) ?? "") ?? 1
        )
    case "keystroke-budget":
        try Commands.keystrokeBudget(
            path: path,
            options: options,
            samples: Int(flagValue("--samples", in: rest) ?? "") ?? 30
        )
    case "occurrence-keystroke":
        guard let raw = flagValue("--at", in: rest), let position = Commands.Position(rawValue: raw) else {
            FileHandle.standardError.write("occurrence-keystroke requires --at start|middle|end\n".data(using: .utf8)!)
            exit(1)
        }
        try Commands.occurrenceKeystroke(
            path: path,
            position: position,
            options: options,
            samples: Int(flagValue("--samples", in: rest) ?? "") ?? 1
        )
    case "goto":
        guard let raw = flagValue("--percent", in: rest), let percent = Int(raw) else {
            FileHandle.standardError.write("goto requires --percent N\n".data(using: .utf8)!)
            exit(1)
        }
        try Commands.goto(path: path, percent: percent, options: options)
    case "search":
        guard let pattern = flagValue("--pattern", in: rest) else {
            FileHandle.standardError.write("search requires --pattern TEXT\n".data(using: .utf8)!)
            exit(1)
        }
        try Commands.search(path: path, pattern: pattern, regex: hasFlag("--regex", in: rest), options: options)
    case "save":
        try Commands.save(path: path, options: options)
    default:
        printUsageAndExit()
    }
} catch {
    FileHandle.standardError.write("Error: \(error)\n".data(using: .utf8)!)
    exit(1)
}
