import Foundation
import Penumbra
struct WindowedSource: FindTextSource, @unchecked Sendable {
    let text: NSString
    var utf16Length: Int { text.length }
    func substring(utf16Offset: Int, length: Int) -> String {
        let start = max(0, min(utf16Offset, text.length))
        return text.substring(with: NSRange(location: start, length: min(length, text.length - start)))
    }
}
@main struct AuditRegex {
    static func main() {
        let text = "START" + String(repeating: "a", count: 1_200_000) + "END"
        let options = FindSearchOptions(query: "(?s)START.*END", matchCase: true, useRegex: true)
        let contiguous = FindSearchEngine.search(options: options, in: text, anchorLocation: 0)
        let windowed = FindSearchEngine.search(options: options, in: WindowedSource(text: text as NSString), anchorLocation: 0)
        let independent = try! NSRegularExpression(pattern: "(?s)START.*END").numberOfMatches(in: text, range: NSRange(location: 0, length: (text as NSString).length))
        print("independent matches: \(independent)")
        print("utf16 length: \((text as NSString).length)")
        print("contiguous matches: \(contiguous.matchCount), error: \(String(describing: contiguous.errorMessage))")
        print("windowed matches: \(windowed.matchCount), error: \(String(describing: windowed.errorMessage))")
    }
}
