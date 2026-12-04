import Foundation

/// One file in a reference-graph shard: where it is, the stamp it was resolved at, and what it resolved to.
struct JavaReferenceGraphEntry: Sendable, Equatable {
    var relativePath: String
    var stamp: JavaStamp
    var references: JavaFileReferences
}

/// Persists the resolved references of one source root (`xrefs.idx`): for each file, what every identifier in it
/// resolved to, the stamp it was resolved at, and the hashes of its declaration surface. Same style as the other
/// shards: a shared string table, little-endian integers, an atomic write, its own magic and format version.
///
/// Format (little-endian):
/// ```
/// magic: "PJXR" (4 bytes)
/// formatVersion: UInt32
/// fileCount: UInt32
/// stringTable: UInt32 byteLength, then the table (see StringTableBuilder)
/// files: [UInt32 pathStringID, Int64 size, Float64 modificationDate, UInt64 surfaceHash, UInt64 hierarchyHash,
///         UInt64 contentHash, UInt32 blobOffset, UInt32 blobLength, UInt32 damagedCount] * fileCount   (56 bytes each)
/// blobs, one per file (offsets are from the start of this section):
///     UInt32 symbolCount, [UInt32 symbolStringID] * symbolCount     (the distinct symbols the file references)
///     UInt32 referenceCount,
///         [UInt32 symbolSlot, UInt32 byteStart, UInt32 byteLength, UInt8 kind, UInt8 confidence] * referenceCount
///     UInt32 declarationCount, [UInt32 nameStringID, UInt64 declarationHash] * declarationCount
///     UInt32 hierarchyCount, [UInt32 hierarchyEntryStringID] * hierarchyCount
///     [UInt32 byteStart, UInt32 byteEnd] * damagedCount        (the ranges whose answers are not stored)
/// ```
struct JavaReferenceGraphShardWriter {
    static let formatVersion: UInt32 = 2
    static let magic: [UInt8] = Array("PJXR".utf8)

    func write(_ entries: [JavaReferenceGraphEntry], to url: URL) throws {
        var strings = StringTableBuilder()
        var records = Data()
        var blobs = Data()
        for entry in entries {
            let blob = Self.encodeBlob(entry.references, strings: &strings)
            records.appendUInt32LE(strings.id(for: entry.relativePath))
            records.appendInt64LE(entry.stamp.size)
            records.appendFloat64LE(entry.stamp.modificationDate)
            records.appendUInt64LE(entry.references.surfaceHash)
            records.appendUInt64LE(entry.references.hierarchyHash)
            records.appendUInt64LE(entry.references.contentHash)
            records.appendUInt32LE(UInt32(blobs.count))
            records.appendUInt32LE(UInt32(blob.count))
            records.appendUInt32LE(UInt32(entry.references.damaged.count))
            blobs.append(blob)
        }
        var out = Data()
        out.append(contentsOf: Self.magic)
        out.appendUInt32LE(Self.formatVersion)
        out.appendUInt32LE(UInt32(entries.count))
        let encodedStrings = strings.encoded()
        out.appendUInt32LE(UInt32(encodedStrings.count))
        out.append(encodedStrings)
        out.append(records)
        out.append(blobs)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try out.write(to: url, options: .atomic)
    }

    private static func encodeBlob(_ file: JavaFileReferences, strings: inout StringTableBuilder) -> Data {
        var slots: [String: UInt32] = [:]
        var symbols: [String] = []
        for reference in file.references where slots[reference.symbol] == nil {
            slots[reference.symbol] = UInt32(symbols.count)
            symbols.append(reference.symbol)
        }
        var blob = Data()
        blob.appendUInt32LE(UInt32(symbols.count))
        for symbol in symbols { blob.appendUInt32LE(strings.id(for: symbol)) }
        blob.appendUInt32LE(UInt32(file.references.count))
        for reference in file.references {
            blob.appendUInt32LE(slots[reference.symbol] ?? 0)
            blob.appendUInt32LE(UInt32(reference.byteStart))
            blob.appendUInt32LE(UInt32(reference.byteLength))
            blob.append(Self.code(of: reference.kind))
            blob.append(reference.confidence == .exact ? 0 : 1)
        }
        let names = file.declarations.keys.sorted()
        blob.appendUInt32LE(UInt32(names.count))
        for name in names {
            blob.appendUInt32LE(strings.id(for: name))
            blob.appendUInt64LE(file.declarations[name] ?? 0)
        }
        blob.appendUInt32LE(UInt32(file.hierarchy.count))
        for entry in file.hierarchy { blob.appendUInt32LE(strings.id(for: entry)) }
        for range in file.damaged {
            blob.appendUInt32LE(UInt32(range.lowerBound))
            blob.appendUInt32LE(UInt32(range.upperBound))
        }
        return blob
    }

    static func code(of kind: JavaUsage.Kind) -> UInt8 {
        switch kind {
        case .declaration: return 0
        case .read: return 1
        case .write: return 2
        case .call: return 3
        case .typeReference: return 4
        case .import: return 5
        case .constructorCall: return 6
        case .methodReference: return 7
        }
    }

    static func kind(of code: UInt8) -> JavaUsage.Kind? {
        switch code {
        case 0: return .declaration
        case 1: return .read
        case 2: return .write
        case 3: return .call
        case 4: return .typeReference
        case 5: return .import
        case 6: return .constructorCall
        case 7: return .methodReference
        default: return nil
        }
    }
}

/// Reads a shard written by ``JavaReferenceGraphShardWriter``. The file table and each file's symbol list are parsed
/// at `init` (the file is memory-mapped), which is all a "which files reference this symbol" question needs; a file's
/// references are only decoded when it is asked for.
final class JavaReferenceGraphShardReader: @unchecked Sendable {
    struct FileRecord: Sendable {
        let relativePath: String
        let stamp: JavaStamp
        let surfaceHash: UInt64
        let hierarchyHash: UInt64
        let contentHash: UInt64
        /// How many byte ranges of the file are not stored (0: it parsed cleanly).
        let damagedCount: Int
        fileprivate let blobOffset: Int
        fileprivate let blobLength: Int
    }

    let files: [FileRecord]
    private let data: Data
    private let blobsBase: Int
    private let strings: [String]
    /// symbol key -> ids of the files that reference it
    private let postings: [String: [Int]]
    private let indexByPath: [String: Int]

    init(url: URL) throws {
        let data = try Data(contentsOf: url, options: [.mappedIfSafe])
        self.data = data
        guard data.count >= 4, Array(data.prefix(4)) == JavaReferenceGraphShardWriter.magic else { throw JavaIndexStoreError.badMagic }
        var cursor = 4
        guard cursor + 8 <= data.count else { throw JavaIndexStoreError.corrupt("header") }
        let version = data.readUInt32LE(at: cursor); cursor += 4
        guard version == JavaReferenceGraphShardWriter.formatVersion else {
            throw JavaIndexStoreError.unsupportedFormatVersion(found: Int(version), expected: Int(JavaReferenceGraphShardWriter.formatVersion))
        }
        let fileCount = Int(data.readUInt32LE(at: cursor)); cursor += 4
        guard cursor + 4 <= data.count else { throw JavaIndexStoreError.corrupt("string table") }
        let stringsLength = Int(data.readUInt32LE(at: cursor)); cursor += 4
        guard cursor + stringsLength <= data.count else { throw JavaIndexStoreError.corrupt("string table") }
        let strings = StringTableBuilder.decode(data.subdata(in: cursor..<(cursor + stringsLength)))
        cursor += stringsLength
        self.strings = strings

        let recordSize = 56
        guard cursor + fileCount * recordSize <= data.count else { throw JavaIndexStoreError.corrupt("file table") }
        let blobsBase = cursor + fileCount * recordSize
        self.blobsBase = blobsBase
        var records: [FileRecord] = []
        records.reserveCapacity(fileCount)
        var byPath: [String: Int] = [:]
        byPath.reserveCapacity(fileCount)
        for index in 0..<fileCount {
            let at = cursor + index * recordSize
            let pathID = Int(data.readUInt32LE(at: at))
            guard pathID < strings.count else { throw JavaIndexStoreError.corrupt("path id") }
            let record = FileRecord(
                relativePath: strings[pathID],
                stamp: JavaStamp(size: Int64(bitPattern: data.readUInt64LE(at: at + 4)), modificationDate: Double(bitPattern: data.readUInt64LE(at: at + 12))),
                surfaceHash: data.readUInt64LE(at: at + 20), hierarchyHash: data.readUInt64LE(at: at + 28),
                contentHash: data.readUInt64LE(at: at + 36),
                damagedCount: Int(data.readUInt32LE(at: at + 52)),
                blobOffset: Int(data.readUInt32LE(at: at + 44)), blobLength: Int(data.readUInt32LE(at: at + 48)))
            guard blobsBase + record.blobOffset + record.blobLength <= data.count else { throw JavaIndexStoreError.corrupt("blob") }
            records.append(record)
            byPath[record.relativePath] = index
        }
        self.files = records
        self.indexByPath = byPath

        var postings: [String: [Int]] = [:]
        for (index, record) in records.enumerated() {
            let start = blobsBase + record.blobOffset
            guard record.blobLength >= 4 else { throw JavaIndexStoreError.corrupt("blob header") }
            let count = Int(data.readUInt32LE(at: start))
            guard 4 + count * 4 <= record.blobLength else { throw JavaIndexStoreError.corrupt("symbol list") }
            for slot in 0..<count {
                let id = Int(data.readUInt32LE(at: start + 4 + slot * 4))
                guard id < strings.count else { throw JavaIndexStoreError.corrupt("symbol id") }
                postings[strings[id], default: []].append(index)
            }
        }
        self.postings = postings
    }

    func fileIndex(forRelativePath path: String) -> Int? { indexByPath[path] }

    /// Ids (indexes into ``files``) of the files that reference `symbol` (a ``JavaSymbolKey``).
    func fileIDs(referencing symbol: String) -> [Int] { postings[symbol] ?? [] }

    /// Decodes one file's references; nil when its blob is damaged.
    func references(ofFile id: Int) -> JavaFileReferences? {
        guard files.indices.contains(id) else { return nil }
        let record = files[id]
        let base = blobsBase + record.blobOffset
        let end = base + record.blobLength
        var cursor = base
        func u32() -> UInt32? {
            guard cursor + 4 <= end else { return nil }
            defer { cursor += 4 }
            return data.readUInt32LE(at: cursor)
        }
        guard let symbolCount = u32() else { return nil }
        var symbols: [String] = []
        symbols.reserveCapacity(Int(symbolCount))
        for _ in 0..<symbolCount {
            guard let id = u32(), Int(id) < strings.count else { return nil }
            symbols.append(strings[Int(id)])
        }
        guard let referenceCount = u32() else { return nil }
        var references: [JavaStoredReference] = []
        references.reserveCapacity(Int(referenceCount))
        for _ in 0..<referenceCount {
            guard let slot = u32(), let start = u32(), let length = u32(), cursor + 2 <= end, Int(slot) < symbols.count,
                  let kind = JavaReferenceGraphShardWriter.kind(of: data[cursor]) else { return nil }
            let confidence: JavaUsage.Confidence = data[cursor + 1] == 0 ? .exact : .ambiguous
            cursor += 2
            references.append(JavaStoredReference(
                symbol: symbols[Int(slot)], byteStart: Int(start), byteLength: Int(length), kind: kind, confidence: confidence))
        }
        guard let nameCount = u32() else { return nil }
        var declarations: [String: UInt64] = [:]
        for _ in 0..<nameCount {
            guard let id = u32(), Int(id) < strings.count, cursor + 8 <= end else { return nil }
            declarations[strings[Int(id)]] = data.readUInt64LE(at: cursor)
            cursor += 8
        }
        guard let hierarchyCount = u32() else { return nil }
        var hierarchy: [String] = []
        for _ in 0..<hierarchyCount {
            guard let id = u32(), Int(id) < strings.count else { return nil }
            hierarchy.append(strings[Int(id)])
        }
        var damaged: [Range<Int>] = []
        for _ in 0..<record.damagedCount {
            guard let start = u32(), let stop = u32(), start <= stop else { return nil }
            damaged.append(Int(start)..<Int(stop))
        }
        return JavaFileReferences(
            references: references, declarations: declarations, surfaceHash: record.surfaceHash, hierarchyHash: record.hierarchyHash,
            hierarchy: hierarchy, contentHash: record.contentHash, damaged: damaged)
    }

    /// Every file, decoded. A rewrite starts from this; a lookup never needs it.
    func allEntries() -> [JavaReferenceGraphEntry] {
        files.enumerated().compactMap { index, record in
            references(ofFile: index).map { JavaReferenceGraphEntry(relativePath: record.relativePath, stamp: record.stamp, references: $0) }
        }
    }
}
