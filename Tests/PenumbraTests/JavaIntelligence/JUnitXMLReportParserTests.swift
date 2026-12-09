import JavaIntelligence
import XCTest

final class JUnitXMLReportParserTests: XCTestCase {
    func testFailureUsesTheStackFrameSourceInsteadOfTheTestClass() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let xml = """
        <testsuite>
          <testcase classname="app.CalculatorTest" name="adds">
            <failure message="wrong sum">at app.module/app.Assertions.check(Assertions.kt:42)
        at app.CalculatorTest.adds(CalculatorTest.java:10)</failure>
          </testcase>
        </testsuite>
        """
        try xml.write(to: root.appendingPathComponent("TEST-app.CalculatorTest.xml"), atomically: true, encoding: .utf8)
        let helper = root.appendingPathComponent("Assertions.kt")
        let test = root.appendingPathComponent("CalculatorTest.java")
        let result = JUnitXMLReportParser.parseReports(in: [root], projectRoot: root) { name in
            ["app.Assertions": helper, "app.CalculatorTest": test][name]
        }
        XCTAssertEqual(result.cases.first?.sourceFile, helper)
        XCTAssertEqual(result.cases.first?.line, 42)
    }

    func testParsesFailure() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <testsuite name="com.example.FooTest" tests="1" failures="1" skipped="0" time="0.01">
          <testcase classname="com.example.FooTest" name="bar" time="0.01">
            <failure message="expected:&lt;1&gt; but was:&lt;2&gt;">org.opentest4j.AssertionFailedError: expected:&lt;1&gt; but was:&lt;2&gt;</failure>
          </testcase>
        </testsuite>
        """
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("TEST-com.example.FooTest.xml")
        try xml.write(to: file, atomically: true, encoding: .utf8)
        let result = JUnitXMLReportParser.parseReports(in: [dir], projectRoot: dir.deletingLastPathComponent())
        XCTAssertEqual(result.failedCount, 1)
        XCTAssertEqual(result.cases.first?.name, "bar")
        XCTAssertEqual(result.cases.first?.status, .failed)
    }
}
