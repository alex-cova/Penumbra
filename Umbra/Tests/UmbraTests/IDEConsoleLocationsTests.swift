import XCTest
@testable import Umbra

final class IDEConsoleLocationsTests: XCTestCase {
    private func found(_ line: String) -> [IDEConsoleLocations.Location] { IDEConsoleLocations.locations(in: line) }

    func testJavacLine() {
        let line = "/Users/a/p/src/main/java/demo/Foo.java:12: error: cannot find symbol"
        let result = found(line)
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result[0].path, "/Users/a/p/src/main/java/demo/Foo.java")
        XCTAssertEqual(result[0].line, 12)
        XCTAssertNil(result[0].column)
        XCTAssertEqual((line as NSString).substring(with: result[0].range), "/Users/a/p/src/main/java/demo/Foo.java:12")
    }

    func testSwiftAndKotlinAndMavenShapes() {
        XCTAssertEqual(found("/p/Sources/A.swift:7:13: error: x").first.map { [$0.line, $0.column ?? -1] }, [7, 13])
        XCTAssertEqual(found("e: file:///p/src/Main.kt:3:9 Unresolved reference: x").first?.path, "/p/src/Main.kt")
        XCTAssertEqual(found("e: file:///p/src/Main.kt:3:9 Unresolved reference: x").first.map { [$0.line, $0.column ?? -1] }, [3, 9])
        XCTAssertEqual(found("[ERROR] /p/src/Foo.java:[12,5] cannot find symbol").first.map { [$0.line, $0.column ?? -1] }, [12, 5])
        XCTAssertEqual(found("e: /p/src/Old.kt: (4, 2): bad").first.map { [$0.line, $0.column ?? -1] }, [4, 2])
    }

    func testNothingElseIsALocation() {
        XCTAssertTrue(found("> Task :compileJava FAILED").isEmpty)
        XCTAssertTrue(found("BUILD FAILED in 3s").isEmpty)
        XCTAssertTrue(found("see https://example.com/a/b.java:12").first?.path != "https://example.com/a/b.java")
        XCTAssertTrue(found("/p/Foo.java without a line").isEmpty)
        XCTAssertTrue(found("/p/Foo.java:0: zero is not a line").isEmpty)
    }

    func testTwoLocationsInOneLine() {
        XCTAssertEqual(found("/a/A.java:1: error: x (see /a/B.java:2)").map(\.line), [1, 2])
    }

    func testLinkURLRoundTrips() throws {
        let location = try XCTUnwrap(found("/p/a b/Foo.java:12:5: error").first ?? found("/p/Foo.java:12:5: error").first)
        let url = try XCTUnwrap(IDEConsoleLocations.url(for: location))
        let back = try XCTUnwrap(IDEConsoleLocations.location(from: url))
        XCTAssertEqual(back.path, location.path)
        XCTAssertEqual(back.line, 12)
        XCTAssertEqual(back.column, 5)
        XCTAssertNil(IDEConsoleLocations.location(from: URL(string: "https://x.test/")!))
    }
}
