import Foundation

/// Sends one request. A protocol so tests answer without a network.
protocol IDEOSVTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (data: Data, status: Int)
}

struct IDEURLSessionTransport: IDEOSVTransport {
    /// No cookies, no cache on disk, and a limit on how long a stuck request can hold the audit.
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }()

    func send(_ request: URLRequest) async throws -> (data: Data, status: Int) {
        let (data, response) = try await Self.session.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }
}

enum IDEOSVError: LocalizedError, Equatable {
    case http(Int)
    case malformedResponse
    case unreachable(String)

    var errorDescription: String? {
        switch self {
        case .http(let status): "osv.dev answered with HTTP \(status)."
        case .malformedResponse: "osv.dev sent an answer Umbra could not read."
        case .unreachable(let reason): "Couldn't reach osv.dev: \(reason)"
        }
    }
}

/// The two calls of osv.dev's API (https://google.github.io/osv.dev/api/) the audit needs. What is sent
/// is a package name, an ecosystem and a version (or an advisory id): nothing about the project, the
/// machine or the user.
struct IDEOSVClient: Sendable {
    static let baseURL = URL(string: "https://api.osv.dev")!
    /// osv.dev refuses more queries than this in one batch.
    static let maximumBatch = 1000
    private static let maximumPages = 20

    var transport: any IDEOSVTransport = IDEURLSessionTransport()

    /// The ids of the advisories that affect each package, in the order osv.dev lists them. A package
    /// with none is present with an empty list.
    func advisoryIDs(for packages: [IDEAuditPackage]) async throws -> [IDEAuditPackage: [String]] {
        var found: [IDEAuditPackage: [String]] = [:]
        for package in packages { found[package] = [] }
        // A package whose answer was cut off asks again with the token osv.dev gave.
        var pending: [(package: IDEAuditPackage, token: String?)] = Array(Set(packages)).sorted { $0.name < $1.name }.map { ($0, nil) }
        var pages = 0
        while !pending.isEmpty, pages < Self.maximumPages {
            pages += 1
            var next: [(package: IDEAuditPackage, token: String?)] = []
            for start in stride(from: 0, to: pending.count, by: Self.maximumBatch) {
                try Task.checkCancellation()
                let chunk = Array(pending[start..<min(start + Self.maximumBatch, pending.count)])
                let results = try await batch(chunk)
                for (index, result) in results.enumerated() where index < chunk.count {
                    let package = chunk[index].package
                    found[package, default: []].append(contentsOf: result.ids)
                    if let token = result.nextPageToken, !token.isEmpty { next.append((package, token)) }
                }
            }
            pending = next
        }
        return found.mapValues { Array(NSOrderedSet(array: $0)) as? [String] ?? $0 }
    }

    private struct BatchResult {
        let ids: [String]
        let nextPageToken: String?
    }

    private func batch(_ queries: [(package: IDEAuditPackage, token: String?)]) async throws -> [BatchResult] {
        let body: [String: Any] = ["queries": queries.map { query -> [String: Any] in
            var entry: [String: Any] = [
                "package": ["name": query.package.name, "ecosystem": query.package.ecosystem],
                "version": query.package.version
            ]
            if let token = query.token { entry["page_token"] = token }
            return entry
        }]
        var request = URLRequest(url: Self.baseURL.appendingPathComponent("v1/querybatch"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let data = try await perform(request)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = object["results"] as? [[String: Any]], results.count == queries.count
        else { throw IDEOSVError.malformedResponse }
        return results.map { result in
            let ids = (result["vulns"] as? [[String: Any]])?.compactMap { $0["id"] as? String } ?? []
            return BatchResult(ids: ids, nextPageToken: result["next_page_token"] as? String)
        }
    }

    func advisory(id: String) async throws -> IDEOSVAdvisory {
        guard let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else {
            throw IDEOSVError.malformedResponse
        }
        var request = URLRequest(url: Self.baseURL.appendingPathComponent("v1/vulns/\(encoded)"))
        request.httpMethod = "GET"
        let data = try await perform(request)
        guard let advisory = try? JSONDecoder().decode(IDEOSVAdvisory.self, from: data) else {
            throw IDEOSVError.malformedResponse
        }
        return advisory
    }

    private func perform(_ request: URLRequest) async throws -> Data {
        let result: (data: Data, status: Int)
        do {
            result = try await transport.send(request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw IDEOSVError.unreachable((error as? URLError)?.localizedDescription ?? error.localizedDescription)
        }
        guard (200..<300).contains(result.status) else { throw IDEOSVError.http(result.status) }
        return result.data
    }
}
