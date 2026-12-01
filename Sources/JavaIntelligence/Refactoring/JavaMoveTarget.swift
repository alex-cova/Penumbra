import Foundation

/// A source root Move Class can put a type under: one Java source directory of a Gradle module.
public struct JavaMoveTargetRoot: Sendable, Equatable, Codable {
    /// What the picker shows: the module and its source set (`:core main`, `root test`).
    public var label: String
    /// The source directory, as an absolute path.
    public var path: String
    /// The root the type lives under now.
    public var isCurrent: Bool

    public init(label: String, path: String, isCurrent: Bool) {
        self.label = label
        self.path = path
        self.isCurrent = isCurrent
    }

    public static func json(_ roots: [JavaMoveTargetRoot]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? String(decoding: encoder.encode(roots), as: UTF8.self)) ?? "[]"
    }

    public static func roots(fromJSON json: String?) -> [JavaMoveTargetRoot]? {
        guard let json, let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode([JavaMoveTargetRoot].self, from: data)
    }
}
