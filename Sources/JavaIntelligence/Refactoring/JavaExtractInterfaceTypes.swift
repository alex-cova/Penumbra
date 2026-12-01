import Foundation

/// One method the class could hand to a new interface: what the form lists, and what it hands back (with
/// `isSelected` as the user left it).
public struct JavaExtractInterfaceMember: Sendable, Equatable, Codable {
    /// The method's name and parameter types, `apply(int,String)`.
    public var id: String
    /// How the method will read in the interface, `int apply(int x)`.
    public var signature: String
    public var isSelected: Bool

    public init(id: String, signature: String, isSelected: Bool) {
        self.id = id
        self.signature = signature
        self.isSelected = isSelected
    }

    public static func json(_ members: [JavaExtractInterfaceMember]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? String(decoding: encoder.encode(members), as: UTF8.self)) ?? "[]"
    }

    public static func members(fromJSON json: String?) -> [JavaExtractInterfaceMember]? {
        guard let json, let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode([JavaExtractInterfaceMember].self, from: data)
    }
}
