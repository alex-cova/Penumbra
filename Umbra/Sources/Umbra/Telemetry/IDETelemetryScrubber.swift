import Foundation

/// Cleans the little free text an error event carries (an exception's reason, a crash's
/// termination reason) so it holds no file path, URL, e-mail address or quoted text, which is where
/// file names, code and user data turn up. Events never carry file contents in the first place;
/// this is the second line.
enum IDETelemetryScrubber {
    static let maximumLength = 200

    static func scrub(_ text: String) -> String {
        var result = text
        for (pattern, replacement) in rules {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let range = NSRange(result.startIndex..., in: result)
            result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: replacement)
        }
        result = result.trimmingCharacters(in: .whitespacesAndNewlines)
        if result.count > maximumLength {
            result = String(result.prefix(maximumLength)) + "…"
        }
        return result
    }

    /// Applied in order: URLs before paths, so `https://host/a/b` is one `<url>`.
    private static let rules: [(String, String)] = [
        // Quoted text: "…", '…', “…”, ‘…’.
        (#""[^"]*""#, "\"<text>\""),
        (#"'[^']*'"#, "'<text>'"),
        (#"“[^”]*”"#, "“<text>”"),
        (#"‘[^’]*’"#, "‘<text>’"),
        // URLs with a scheme.
        (#"[A-Za-z][A-Za-z0-9+.\-]*://\S+"#, "<url>"),
        // E-mail addresses.
        (#"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}"#, "<email>"),
        // Absolute, home-relative and relative paths with at least one separator.
        (#"(?:~|\.{1,2})?(?:/|\b[^\s/:,;()\[\]{}<>]+/)[^\s:,;()\[\]{}<>]+"#, "<path>"),
        // A bare file name with an extension (Main.java, build.gradle.kts).
        (#"\b[\w\-]+\.(?:[A-Za-z][A-Za-z0-9]{0,9})(?:\.[A-Za-z0-9]{1,9})?\b"#, "<file>"),
    ]
}
