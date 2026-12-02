import XCTest
@testable import JavaIntelligence

/// Not a regression test: `JAVA_FLOW_SWEEP=<directory of .java files>` runs the flow rules over real sources and
/// prints how many findings each rule makes and where the null ones are, so a change to the analyzer can be judged
/// by reading its hits (the notes say to do this before loosening anything). `JAVA_FLOW_SWEEP_SHOW=1` lists them.
final class JavaFlowSweepTests: XCTestCase {
    func testSweep() async throws {
        guard let path = ProcessInfo.processInfo.environment["JAVA_FLOW_SWEEP"] else { throw XCTSkip("set JAVA_FLOW_SWEEP") }
        let show = ProcessInfo.processInfo.environment["JAVA_FLOW_SWEEP_SHOW"] != nil
        let root = URL(fileURLWithPath: path)
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL }
            .filter { $0.pathExtension == "java" } ?? []
        // `JAVA_FLOW_SWEEP_INDEX=1`: index the swept sources themselves, so a call into another file of the sweep resolves
        // and the nullness its annotations promise reaches the flow analysis (the cross-file half).
        var index = JavaIndex()
        if ProcessInfo.processInfo.environment["JAVA_FLOW_SWEEP_INDEX"] != nil {
            var stubs: [JavaClassStub] = []
            for file in files {
                guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
                stubs += JavaSourceStubBuilder.build(source: text, url: file).classes
            }
            let shard = FileManager.default.temporaryDirectory.appendingPathComponent("flow-sweep-\(UUID().uuidString).idx")
            defer { try? FileManager.default.removeItem(at: shard) }
            try JavaIndexShardWriter().write(stubs, stamp: JavaStamp(size: 0, modificationDate: 0), to: shard)
            index = JavaIndex()
            await index.setSources([.init(precedence: 1, reader: try JavaIndexShardReader(url: shard))])
        }
        var counts: [String: Int] = [:]
        var verdictCount = 0
        var parsed = 0
        var lines: [String] = []
        for file in files {
            guard let source = try? String(contentsOf: file, encoding: .utf8), let tree = JavaSyntaxParser().parse(source),
                  let context = JavaInspectionContext(source: source, tree: tree, url: file, index: index) else { continue }
            parsed += 1
            let rules = JavaInspectionRunner.flowRules
            await JavaCallNullness.prepare(context: context)
            verdictCount += tree.declarationCache.calleeVerdictCount
            for finding in JavaInspectionRunner.runFlow(context: context, enabled: rules) {
                counts[finding.id, default: 0] += 1
                if show, finding.id.contains("dereference") || finding.id == "redundant-null-check" || finding.id == "missing-return-statement" {
                    lines.append("\(file.lastPathComponent):\(finding.range.start.line + 1) \(finding.id) \(finding.message)")
                }
            }
        }
        print("FLOW-SWEEP-CALLS cross-file @Nullable verdicts \(verdictCount)")
        print("FLOW-SWEEP files \(parsed) \(counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))")
        let limit = Int(ProcessInfo.processInfo.environment["JAVA_FLOW_SWEEP_LIMIT"] ?? "") ?? 80
        for line in lines.sorted().prefix(limit) { print("FLOW-HIT \(line)") }
    }
}
