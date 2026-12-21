import Foundation

/// Benchmark summary as Markdown, and samples as JSON or CSV.
enum HTTPLoadExport {
    static func markdown(_ summary: HTTPLoadSummary) -> String {
        var lines = [
            "# Benchmark \(summary.method) \(summary.url)",
            "",
            "| Metric | Value |",
            "| --- | --- |",
            "| Connections | \(summary.connections) |",
            String(format: "| Duration | %.1f s |", summary.duration),
            "| Requests | \(summary.completed) |",
            String(format: "| Reqs/sec | %.2f |", summary.requestsPerSecond),
            String(format: "| Latency avg | %.2f ms |", summary.latencyAverage * 1000),
            String(format: "| Latency stdev | %.2f ms |", summary.latencyStdev * 1000),
            String(format: "| Latency min | %.2f ms |", summary.latencyMin * 1000),
            String(format: "| Latency max | %.2f ms |", summary.latencyMax * 1000),
            String(format: "| Latency 50%% | %.2f ms |", summary.latencyP50 * 1000),
            String(format: "| Latency 90%% | %.2f ms |", summary.latencyP90 * 1000),
            String(format: "| Latency 99%% | %.2f ms |", summary.latencyP99 * 1000),
            "| HTTP 1xx | \(summary.status1xx) |",
            "| HTTP 2xx | \(summary.status2xx) |",
            "| HTTP 3xx | \(summary.status3xx) |",
            "| HTTP 4xx | \(summary.status4xx) |",
            "| HTTP 5xx | \(summary.status5xx) |",
            "| HTTP other | \(summary.statusOther) |",
            "| Errors | \(summary.errors) |",
            String(format: "| Throughput | %.2f MB/s |", summary.throughputBytesPerSecond / 1_048_576),
        ]
        if !summary.errorCounts.isEmpty {
            lines.append("")
            lines.append("| Error | Count |")
            lines.append("| --- | --- |")
            for (message, count) in summary.errorCounts.sorted(by: { $0.key < $1.key }) {
                lines.append("| \(message) | \(count) |")
            }
        }
        lines.append("")
        return lines.joined(separator: "\n")
    }

    static func json(_ samples: [HTTPLoadSample]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(samples)
    }

    static func samples(fromJSON data: Data) throws -> [HTTPLoadSample] {
        try JSONDecoder().decode([HTTPLoadSample].self, from: data)
    }

    static func csv(_ samples: [HTTPLoadSample]) -> String {
        var lines = ["elapsed,latency,statusCode,bytes,error"]
        for sample in samples {
            let status = sample.statusCode.map(String.init) ?? ""
            let error = csvField(sample.error ?? "")
            lines.append("\(sample.elapsed),\(sample.latency),\(status),\(sample.bytes),\(error)")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    static func samples(fromCSV text: String) -> [HTTPLoadSample] {
        let rows = text.split(whereSeparator: \.isNewline).map(String.init)
        guard rows.count > 1 else { return [] }
        return rows.dropFirst().compactMap { row in
            let fields = splitCSV(row)
            guard fields.count >= 5,
                  let elapsed = Double(fields[0]),
                  let latency = Double(fields[1]),
                  let bytes = Int(fields[3]) else { return nil }
            let status = fields[2].isEmpty ? nil : Int(fields[2])
            let error = fields[4].isEmpty ? nil : fields[4]
            return HTTPLoadSample(
                elapsed: elapsed,
                latency: latency,
                statusCode: status,
                bytes: bytes,
                error: error
            )
        }
    }

    /// `api.http` writes `api.benchmark.json` beside it. An untitled buffer uses `HTTPHistory`.
    static func fileURL(beside httpFile: URL?, extension ext: String) -> URL {
        if let httpFile {
            return httpFile.deletingPathExtension().appendingPathExtension("benchmark.\(ext)")
        }
        return HTTPSyntax.historyDirectory().appendingPathComponent("benchmark.\(ext)")
    }

    private static func csvField(_ value: String) -> String {
        if value.contains(",") || value.contains("\"") || value.contains("\n") {
            return "\"\(value.replacing("\"", with: "\"\""))\""
        }
        return value
    }

    private static func splitCSV(_ row: String) -> [String] {
        var fields: [String] = []
        var current = ""
        var quoted = false
        var index = row.startIndex
        while index < row.endIndex {
            let character = row[index]
            if quoted {
                if character == "\"" {
                    let next = row.index(after: index)
                    if next < row.endIndex, row[next] == "\"" {
                        current.append("\"")
                        index = next
                    } else {
                        quoted = false
                    }
                } else {
                    current.append(character)
                }
            } else if character == "\"" {
                quoted = true
            } else if character == "," {
                fields.append(current)
                current = ""
            } else {
                current.append(character)
            }
            index = row.index(after: index)
        }
        fields.append(current)
        return fields
    }
}
