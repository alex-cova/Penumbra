import Penumbra
import XCTest

/// Inputs that trap. Run one at a time: a trap ends the test process.
/// `swift test --filter CrashProbes/testRegexReplacementWithHugeGroupNumber`
final class CrashProbes: XCTestCase {
    func testRegexReplacementWithOrdinaryGroupNumber() throws {
        let options = FindSearchOptions(query: "(b)", useRegex: true)
        let result = try FindSearchEngine.replaceAll(options: options, in: "abc", replacement: "[$1]x")
        probe("crash.regexReplace.ordinary", "result='\(result)'")
        XCTAssertEqual(result, "a[b]xc")
    }

    /// `$` + digits that overflow `Int`, followed by any other character, reaches the
    /// `fatalError` in `ReplacementStringParser.takeCharacterInPlaceholder`.
    func testRegexReplacementWithHugeGroupNumber() throws {
        let options = FindSearchOptions(query: "b", useRegex: true)
        probe("crash.regexReplace.huge", "about to replace with '$99999999999999999999x'")
        let result = try FindSearchEngine.replaceAll(options: options, in: "abc", replacement: "$99999999999999999999x")
        probe("crash.regexReplace.huge", "replaceAll (NSRegularExpression template) survived, result='\(result)'")
    }

    /// The Find panel's Replace button (`FindPanelController.replaceCurrentMatch`) calls this.
    func testFindPanelReplaceWithHugeGroupNumber() throws {
        let options = FindSearchOptions(query: "b", useRegex: true)
        probe("crash.findPanelReplace.huge", "about to call replacementText with '$99999999999999999999x'")
        let result = try FindSearchEngine.replacementText(
            options: options, in: "abc", matching: NSRange(location: 1, length: 1), replacement: "$99999999999999999999x"
        )
        probe("crash.findPanelReplace.huge", "survived, result='\(result)'")
    }
}
