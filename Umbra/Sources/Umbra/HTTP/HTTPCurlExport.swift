import Foundation

/// A `curl` command for one prepared request. Digest credentials stay in the file's
/// `Digest user pass` form; Basic is already encoded on the prepared header.
enum HTTPCurlExport {
    static func command(for request: HTTPPreparedRequest) -> String {
        var parts = ["curl", "-X", request.method, quote(request.url.absoluteString)]
        var headers = request.headers
        if let digest = request.digest {
            headers["Authorization"] = "Digest \(digest.username) \(digest.password)"
        }
        for (key, value) in headers.sorted(by: { $0.key.lowercased() < $1.key.lowercased() }) {
            parts.append("-H")
            parts.append(quote("\(key): \(value)"))
        }
        if let body = request.body, !body.isEmpty {
            if let text = String(data: body, encoding: .utf8) {
                parts.append("--data-binary")
                parts.append(quote(text))
            } else {
                parts.append("--data-binary")
                parts.append(quote("<\(body.count) bytes of binary data>"))
            }
        }
        return parts.joined(separator: " ")
    }

    static func quote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
