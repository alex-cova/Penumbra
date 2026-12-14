import Foundation

public enum Query {
    public static var highlightsFileURL: URL {
        Bundle.module.url(forResource: "highlights", withExtension: "scm")!
    }
}
