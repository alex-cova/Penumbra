import EditorIntelligence
import XCTest
@testable import Umbra

@MainActor
final class IDEUsagesGroupingTests: XCTestCase {
    private func location(_ kind: String, line: Int, url: URL) -> Location {
        let position = TextPosition(line: line, column: 0, utf16Offset: 0)
        return Location(
            documentID: DocumentID(), url: url,
            range: TextRange(start: position, end: TextPosition(line: line, column: 4, utf16Offset: 4)),
            displayName: "\(url.lastPathComponent):\(line + 1)",
            usage: Location.UsageInfo(kindLabel: kind, isAmbiguous: false, lineText: "hits;", matchRange: NSRange(location: 0, length: 4), line: line)
        )
    }

    func testUsagesGroupByKindWithinAFile() throws {
        let a = URL(fileURLWithPath: "/tmp/A.java")
        let b = URL(fileURLWithPath: "/tmp/B.java")
        let store = IDEUsagesStore()
        store.show([
            location("write", line: 1, url: a),
            location("read", line: 2, url: a),
            location("write", line: 3, url: a),
            location("call", line: 4, url: b),
        ])
        XCTAssertEqual(store.files.map(\.url.lastPathComponent), ["A.java", "B.java"])
        XCTAssertEqual(store.files[0].groups.map(\.kindLabel), ["write", "read"])
        XCTAssertEqual(store.files[0].groups.map(\.usages.count), [2, 1])
        XCTAssertEqual(store.files[0].groups.map(\.title), ["Write access", "Read access"])
        XCTAssertEqual(store.files[1].groups.map(\.kindLabel), ["call"])
        XCTAssertEqual(store.files[1].groups.map(\.title), ["Calls"])
        XCTAssertEqual(store.count, 4)
    }

    func testAFileWithOneKindIsStillOneGroup() throws {
        let file = URL(fileURLWithPath: "/tmp/Only.java")
        let store = IDEUsagesStore()
        store.show([location("read", line: 0, url: file), location("read", line: 1, url: file)])
        XCTAssertEqual(store.files.first?.groups.count, 1)
        XCTAssertEqual(store.files.first?.groups.first?.kindLabel, "read")
    }
}
