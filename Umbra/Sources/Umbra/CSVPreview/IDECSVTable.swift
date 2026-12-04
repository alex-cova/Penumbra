import Foundation

/// A delimited text file as a table: the first record is the header. Pure and `Sendable`, so a
/// large buffer can be parsed off the main actor.
struct IDECSVTable: Sendable, Equatable {
    /// Most data rows kept; the rest of a larger file is dropped and `isTruncated` is set.
    static let maximumRows = 200_000

    var header: [String] = []
    var rows: [[String]] = []
    /// Zero-based line of the buffer each row starts on, parallel to `rows`.
    var sourceLines: [Int] = []
    var columnCount = 0
    var isTruncated = false
    var delimiter: Character = ","

    static let empty = IDECSVTable()

    /// The separator to use: tab for TSV; for CSV the most frequent of comma, semicolon and tab
    /// on the first line outside quotes (European exports use `;`), comma on a tie.
    static func delimiter(forIdentifier identifier: String?, sample: String) -> Character {
        if identifier == "tsv" { return "\t" }
        var counts: [UInt8: Int] = [0x2C: 0, 0x3B: 0, 0x09: 0]
        var inQuotes = false
        for byte in sample.utf8 {
            if byte == 0x22 {
                inQuotes.toggle()
            } else if !inQuotes {
                if byte == 0x0A || byte == 0x0D { break }
                if counts[byte] != nil { counts[byte, default: 0] += 1 }
            }
        }
        var best: UInt8 = 0x2C
        for candidate: UInt8 in [0x3B, 0x09] where counts[candidate, default: 0] > counts[best, default: 0] {
            best = candidate
        }
        return Character(UnicodeScalar(best))
    }

    /// RFC 4180: quoted fields may hold the delimiter, line breaks and `""`; `\n`, `\r\n` and a
    /// lone `\r` end a record; blank lines are skipped; short records are padded to the widest.
    static func parse(_ text: String, delimiter: Character) -> IDECSVTable {
        let parsed = scan(text, delimiter: delimiter, recordLimit: maximumRows + 1)
        let records = parsed.records
        guard let header = records.first else { return .empty }
        let width = records.reduce(0) { max($0, $1.count) }
        var rows = Array(records.dropFirst())
        for row in rows.indices where rows[row].count < width {
            rows[row].append(contentsOf: repeatElement("", count: width - rows[row].count))
        }
        var paddedHeader = header
        if paddedHeader.count < width {
            paddedHeader.append(contentsOf: repeatElement("", count: width - paddedHeader.count))
        }
        return IDECSVTable(
            header: paddedHeader,
            rows: rows,
            sourceLines: Array(parsed.lines.dropFirst()),
            columnCount: width,
            isTruncated: parsed.truncated,
            delimiter: delimiter
        )
    }

    /// Display name for a column: its header text, or `"Column N"` (1-based) when blank.
    func columnTitle(at index: Int) -> String {
        guard index >= 0, index < header.count, !header[index].isEmpty else {
            return "Column \(index + 1)"
        }
        return header[index]
    }

    /// Formats `rowOrder` (indices into `rows`) for the clipboard.
    ///
    /// - When a single column is requested (via `columns` or on a 1-column table), values are
    ///   placed one per line without delimiter quoting; only fields containing embedded line
    ///   breaks are RFC 4180 quoted.
    /// - When multiple columns are requested, fields are RFC 4180 quoted and joined by `delimiter`.
    func formattedCopy(
        rowOrder: [Int],
        columns: [Int]? = nil,
        includeHeader: Bool = false
    ) -> String {
        let selectedColumns = (columns ?? Array(0..<columnCount)).filter { $0 >= 0 && $0 < columnCount }
        guard !selectedColumns.isEmpty else { return "" }

        var lines: [String] = []
        lines.reserveCapacity(rowOrder.count + (includeHeader ? 1 : 0))

        if selectedColumns.count == 1 {
            let column = selectedColumns[0]
            if includeHeader {
                lines.append(Self.quotedSingleColumn(column < header.count ? header[column] : ""))
            }
            for rowIndex in rowOrder where rowIndex >= 0 && rowIndex < rows.count {
                let row = rows[rowIndex]
                let value = column < row.count ? row[column] : ""
                lines.append(Self.quotedSingleColumn(value))
            }
        } else {
            let separator = String(delimiter)
            if includeHeader {
                lines.append(
                    selectedColumns
                        .map { Self.quoted($0 < header.count ? header[$0] : "", delimiter: separator) }
                        .joined(separator: separator)
                )
            }
            for rowIndex in rowOrder where rowIndex >= 0 && rowIndex < rows.count {
                let row = rows[rowIndex]
                lines.append(
                    selectedColumns
                        .map { Self.quoted($0 < row.count ? row[$0] : "", delimiter: separator) }
                        .joined(separator: separator)
                )
            }
        }
        return lines.joined(separator: "\n")
    }

    static func quoted(_ value: String, delimiter: String) -> String {
        guard value.contains(delimiter) || value.contains("\"") || value.contains("\n") || value.contains("\r") else {
            return value
        }
        return "\"" + value.replacing("\"", with: "\"\"") + "\""
    }

    private static func quotedSingleColumn(_ value: String) -> String {
        guard value.contains("\n") || value.contains("\r") else { return value }
        return "\"" + value.replacing("\"", with: "\"\"") + "\""
    }

    /// Headerless clipboard input. Preserve blank records and reject ragged or damaged input.
    static func clipboardRecords(_ text: String, delimiter: Character, cellLimit: Int) -> [[String]]? {
        guard !text.isEmpty else { return nil }
        let parsed = scan(text, delimiter: delimiter, recordLimit: cellLimit, fieldLimit: cellLimit)
        guard !parsed.truncated, !parsed.invalidQuotes, let first = parsed.records.first,
              parsed.records.allSatisfy({ $0.count == first.count }) else { return nil }
        return parsed.records
    }

    private static func scan(
        _ text: String, delimiter: Character, recordLimit: Int, fieldLimit: Int? = nil
    ) -> (records: [[String]], lines: [Int], truncated: Bool, invalidQuotes: Bool) {
        guard let delimiterByte = delimiter.asciiValue else { return ([], [], false, true) }
        let quote: UInt8 = 0x22
        let lineFeed: UInt8 = 0x0A
        let carriageReturn: UInt8 = 0x0D

        let bytes = Array(text.utf8)
        var records: [[String]] = []
        var lines: [Int] = []
        var record: [String] = []
        var field: [UInt8] = []
        var line = 0
        var recordLine = 0
        var inQuotes = false
        var atFieldStart = true
        var sawQuote = false
        var truncated = false
        var invalidQuotes = false
        var quoteClosed = false
        var fieldCount = 0

        func endField() {
            record.append(String(decoding: field, as: UTF8.self))
            field.removeAll(keepingCapacity: true)
            atFieldStart = true
            quoteClosed = false
            fieldCount += 1
        }

        /// Returns false once the row cap is exceeded.
        func endRecord() -> Bool {
            endField()
            defer {
                record.removeAll(keepingCapacity: true)
                sawQuote = false
            }
            if fieldLimit == nil, record.count == 1, record[0].isEmpty, !sawQuote { return true }
            records.append(record)
            lines.append(recordLine)
            return records.count <= recordLimit
        }

        var index = 0
        let count = bytes.count
        scan: while index < count {
            let byte = bytes[index]
            if inQuotes {
                if byte == quote {
                    if index + 1 < count, bytes[index + 1] == quote {
                        field.append(quote)
                        index += 1
                    } else {
                        inQuotes = false
                        quoteClosed = true
                    }
                } else {
                    if byte == lineFeed { line += 1 }
                    field.append(byte)
                }
            } else if byte == quote, atFieldStart {
                inQuotes = true
                sawQuote = true
                atFieldStart = false
            } else if byte == delimiterByte {
                endField()
            } else if byte == lineFeed || byte == carriageReturn {
                if byte == carriageReturn, index + 1 < count, bytes[index + 1] == lineFeed { index += 1 }
                if !endRecord() {
                    truncated = true
                    records.removeLast()
                    lines.removeLast()
                    break scan
                }
                line += 1
                recordLine = line
            } else {
                if quoteClosed { invalidQuotes = true }
                field.append(byte)
                atFieldStart = false
            }
            if let fieldLimit, fieldCount > fieldLimit { return ([], [], true, invalidQuotes) }
            index += 1
        }
        if !truncated, !field.isEmpty || !record.isEmpty || sawQuote {
            if !endRecord() {
                truncated = true
                records.removeLast()
                lines.removeLast()
            }
        }

        return (records, lines, truncated || fieldLimit.map { fieldCount > $0 } == true, invalidQuotes || inQuotes)
    }
}
