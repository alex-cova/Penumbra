import Foundation

/// File locations in a line of build output (`/abs/Foo.java:12: error: …`), so the Gradle, Maven, npm and SwiftPM
/// consoles can make them clickable. Pure: it reads the line and says where each location is; whether the file exists
/// is for the click to find out.
enum IDEConsoleLocations {
    struct Location: Equatable {
        /// The characters to underline: the path and its position, as written.
        var range: NSRange
        var path: String
        var line: Int
        var column: Int?
    }

    private static let extensions = "java|kt|kts|groovy|scala|swift|ts|tsx|js|jsx|mjs|c|cc|cpp|h|hpp|m|mm|go|rs|py|rb"
    private static let path = #"(?:file://)?(/[^\s:\[\]()"'<>]+\.(?:"# + extensions + #"))"#
    /// `Foo.java:12`, `Foo.java:12:5`, Maven's `Foo.java:[12,5]`, and Kotlin's older `Foo.kt: (12, 5)`.
    private static let pattern = try! NSRegularExpression(
        pattern: path + #"(?::(\d+)(?::(\d+))?|:\[(\d+),(\d+)\]|: \((\d+), (\d+)\))"#)

    static func locations(in text: String) -> [Location] {
        let ns = text as NSString
        var result: [Location] = []
        pattern.enumerateMatches(in: text, range: NSRange(location: 0, length: ns.length)) { match, _, _ in
            guard let match, match.range(at: 1).location != NSNotFound else { return }
            func number(_ index: Int) -> Int? {
                let range = match.range(at: index)
                return range.location == NSNotFound ? nil : Int(ns.substring(with: range))
            }
            let line = number(2) ?? number(4) ?? number(6)
            guard let line, line > 0 else { return }
            let column = number(3) ?? number(5) ?? number(7)
            result.append(Location(
                range: match.range, path: ns.substring(with: match.range(at: 1)), line: line, column: column))
        }
        return result
    }

    // MARK: - Link URLs

    static func url(for location: Location) -> URL? {
        var components = URLComponents()
        components.scheme = "umbra-location"
        components.host = "open"
        components.queryItems = [
            URLQueryItem(name: "path", value: location.path),
            URLQueryItem(name: "line", value: String(location.line)),
        ] + (location.column.map { [URLQueryItem(name: "column", value: String($0))] } ?? [])
        return components.url
    }

    static func location(from url: URL) -> (path: String, line: Int, column: Int?)? {
        guard url.scheme == "umbra-location",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let path = items.first(where: { $0.name == "path" })?.value,
              let line = items.first(where: { $0.name == "line" })?.value.flatMap(Int.init) else { return nil }
        return (path, line, items.first(where: { $0.name == "column" })?.value.flatMap(Int.init))
    }
}
