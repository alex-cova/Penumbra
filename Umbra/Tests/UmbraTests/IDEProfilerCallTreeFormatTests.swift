import JavaIntelligence
@testable import Umbra
import XCTest

final class IDEProfilerCallTreeFormatTests: XCTestCase {
    func testPercentReadsLikeIntelliJs() {
        XCTAssertEqual(IDEProfilerCallTreeFormat.percentText(55.5), "55.5%")
        XCTAssertEqual(IDEProfilerCallTreeFormat.percentText(1), "1.0%")
        XCTAssertEqual(IDEProfilerCallTreeFormat.percentText(0.4), "< 1 %")
        XCTAssertEqual(IDEProfilerCallTreeFormat.percentText(0), "0%")
        XCTAssertTrue(IDEProfilerCallTreeFormat.isHot(31.2))
        XCTAssertFalse(IDEProfilerCallTreeFormat.isHot(6.3))
    }

    func testLibraryCallsText() {
        XCTAssertNil(IDEProfilerCallTreeFormat.libraryCallsText(0))
        XCTAssertEqual(IDEProfilerCallTreeFormat.libraryCallsText(1), "+1 library call")
        XCTAssertEqual(IDEProfilerCallTreeFormat.libraryCallsText(4_414), "+4,414 library calls")
    }

    func testSignatureKeepsClassNameAndParametersApart() {
        let symbols = JavaProfileSymbols()
        let method = symbols.internMethod(
            className: "java.util.Spliterators$IteratorSpliterator", name: "forEachRemaining", parameters: "Consumer"
        )
        let frame = symbols.internFrame(method: method, line: 1_939)
        XCTAssertEqual(
            IDEProfilerCallTreeFormat.signature(frame: frame, symbols: symbols),
            .init(prefix: "java.util.Spliterators$IteratorSpliterator.", name: "forEachRemaining", parameters: "(Consumer)")
        )
        let marker = symbols.internFrame(method: symbols.internMethod(className: "", name: "new byte[]", parameters: ""), line: 0)
        XCTAssertEqual(IDEProfilerCallTreeFormat.signature(frame: marker, symbols: symbols).prefix, "")
        XCTAssertEqual(
            IDEProfilerCallTreeFormat.signature(frame: JavaProfileTree.otherFrame, symbols: symbols).name, "(other)"
        )
    }

    func testLibraryCallCountsCountBelowANodeAndSkipProjectFrames() {
        let symbols = JavaProfileSymbols()
        func frame(_ className: String, _ name: String) -> Int32 {
            symbols.internFrame(method: symbols.internMethod(className: className, name: name, parameters: ""), line: 1)
        }
        let run = frame("java.lang.Thread", "run"), app = frame("app.Main", "main")
        let lib = frame("org.lib.Util", "go"), jdk = frame("java.util.List", "add")
        var tree = JavaProfileTree()
        tree.add(stack: [run, app, lib, jdk], weight: 3)
        tree.add(stack: [run, app], weight: 1)
        let counts = IDEProfilerCallTreeFormat.libraryCallCounts(tree: tree) { frame in
            let name = symbols.method(ofFrame: frame).className
            return name.hasPrefix("java.") || name.hasPrefix("org.")
        }
        let thread = tree.children(of: JavaProfileTree.root)[0]
        let main = tree.children(of: thread)[0]
        XCTAssertEqual(counts[JavaProfileTree.root], 3, "Thread.run, Util.go and List.add; app.Main is the project's")
        XCTAssertEqual(counts[thread], 2)
        XCTAssertEqual(counts[main], 2)
        let leaf = tree.children(of: tree.children(of: main)[0])[0]
        XCTAssertEqual(counts[leaf], 0)
    }

    func testNodesAFilterEmptiedDoNotCount() {
        let symbols = JavaProfileSymbols()
        let a = symbols.internFrame(method: symbols.internMethod(className: "java.A", name: "a", parameters: ""), line: 1)
        let b = symbols.internFrame(method: symbols.internMethod(className: "java.B", name: "b", parameters: ""), line: 1)
        var tree = JavaProfileTree()
        let leaf = tree.add(stack: [a, b], weight: 1) ?? 0
        let emptied = tree.reweighted(selfCounts: [Int](repeating: 0, count: tree.nodeCount))
        XCTAssertGreaterThan(leaf, 0)
        XCTAssertEqual(IDEProfilerCallTreeFormat.libraryCallCounts(tree: emptied) { _ in true }, [0, 0, 0])
    }
}
