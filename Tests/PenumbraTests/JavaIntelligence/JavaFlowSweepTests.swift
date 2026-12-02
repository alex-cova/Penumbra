import XCTest
@testable import JavaIntelligence

/// Not a regression test: `JAVA_FLOW_SWEEP=<directory of .java files>` runs the flow rules over real sources and
/// prints how many findings each rule makes and where the null ones are, so a change to the analyzer can be judged
/// by reading its hits (the notes say to do this before loosening anything). `JAVA_FLOW_SWEEP_SHOW=1` lists them.
final class JavaFlowSweepTests: XCTestCase {
    func testSweep() throws {
        guard let path = ProcessInfo.processInfo.environment["JAVA_FLOW_SWEEP"] else { throw XCTSkip("set JAVA_FLOW_SWEEP") }
        let show = ProcessInfo.processInfo.environment["JAVA_FLOW_SWEEP_SHOW"] != nil
        let root = URL(fileURLWithPath: path)
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL }
            .filter { $0.pathExtension == "java" } ?? []
        var counts: [String: Int] = [:]
        var parsed = 0
        var lines: [String] = []
        for file in files {
            guard let source = try? String(contentsOf: file, encoding: .utf8), let tree = JavaSyntaxParser().parse(source),
                  let context = JavaInspectionContext(source: source, tree: tree, url: file, index: JavaIndex()) else { continue }
            parsed += 1
            let rules = JavaInspectionRunner.flowRules
            for finding in JavaInspectionRunner.runFlow(context: context, enabled: rules) {
                counts[finding.id, default: 0] += 1
                if show, finding.id.contains("dereference") || finding.id == "redundant-null-check" || finding.id == "missing-return-statement" {
                    lines.append("\(file.lastPathComponent):\(finding.range.start.line + 1) \(finding.id) \(finding.message)")
                }
            }
        }
        print("FLOW-SWEEP files \(parsed) \(counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))")
        let limit = Int(ProcessInfo.processInfo.environment["JAVA_FLOW_SWEEP_LIMIT"] ?? "") ?? 80
        for line in lines.sorted().prefix(limit) { print("FLOW-HIT \(line)") }
    }
}
