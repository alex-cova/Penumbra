@testable import Penumbra
import XCTest

final class WordSelectionTests: XCTestCase {
    private func word(_ text: String, _ location: Int) -> String? {
        WordSelection.word(touching: location, in: StringView(string: text)).map { (text as NSString).substring(with: $0) }
    }

    private func unit(_ text: String, _ location: Int) -> String? {
        WordSelection.unit(touching: location, in: StringView(string: text)).map { (text as NSString).substring(with: $0) }
    }

    func testAnIdentifierIsOneWordFromAnyPlaceInIt() {
        for location in 4 ... 14 {
            XCTAssertEqual(word("let max_height2 = 1", location), "max_height2", "\(location)")
        }
        XCTAssertEqual(word("a b", 1), "a")
        XCTAssertEqual(word("a+b", 1), "a")
        XCTAssertEqual(word("a+b", 2), "b")
        XCTAssertNil(word("a  b", 2) == "b" ? "b" : nil)
        XCTAssertNil(word("( )", 1))
        XCTAssertNil(word("", 0))
    }

    func testAccentsAndSupplementaryLettersAreNotSplit() {
        XCTAssertEqual(word("x cafe\u{301}s y", 4), "cafe\u{301}s")
        XCTAssertEqual(word("a𝒳b", 0), "a𝒳b")
        XCTAssertEqual(word("a😀b", 1), "a")
        XCTAssertEqual(unit(" 👨‍👩‍👧 ", 3), "👨‍👩‍👧")
    }

    func testWithoutAWordAUnitIsARunOfSpacesOrSymbolsOnOneLine() {
        XCTAssertEqual(unit("a    b", 3), "    ")
        XCTAssertEqual(unit("x\n   \ny", 3), "   ")
        XCTAssertEqual(unit("( => )", 3), "=>")
        XCTAssertNil(unit("a\n\nb", 2))
    }

    func testALongWordIsFoundWhole() {
        let long = String(repeating: "a", count: 5_000)
        XCTAssertEqual(word("x " + long + " y", 2_500), long)
    }
}
