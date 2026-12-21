import XCTest
@testable import Umbra

final class IDETelemetryScrubberTests: XCTestCase {
    func testPathsAreRemoved() {
        XCTAssertEqual(
            IDETelemetryScrubber.scrub("Could not open /Users/alex/work/App/Main.java: no such file"),
            "Could not open <path>: no such file"
        )
        XCTAssertEqual(IDETelemetryScrubber.scrub("Failed at ~/Projects/x and src/main/Foo.kt"), "Failed at <path> and <path>")
    }

    func testQuotedTextURLsAndAddressesAreRemoved() {
        XCTAssertEqual(IDETelemetryScrubber.scrub("Key 'password' missing in \"config\""), "Key '<text>' missing in \"<text>\"")
        XCTAssertEqual(IDETelemetryScrubber.scrub("see https://example.com/a/b?c=d or mail alex@example.com"), "see <url> or mail <email>")
    }

    func testFileNamesAreRemoved() {
        XCTAssertEqual(IDETelemetryScrubber.scrub("Build.gradle.kts failed in Main.java at line 3"), "<file> failed in <file> at line 3")
    }

    func testOrdinaryReasonsAreKept() {
        let reason = "*** -[__NSArrayM objectAtIndex:]: index 5 beyond bounds [0 .. 3]"
        XCTAssertEqual(IDETelemetryScrubber.scrub(reason), reason)
        XCTAssertEqual(IDETelemetryScrubber.scrub("Namespace SIGNAL, Code 11"), "Namespace SIGNAL, Code 11")
    }

    func testLongTextIsCut() {
        let scrubbed = IDETelemetryScrubber.scrub(String(repeating: "x ", count: 500))
        XCTAssertLessThanOrEqual(scrubbed.count, IDETelemetryScrubber.maximumLength + 1)
    }
}
