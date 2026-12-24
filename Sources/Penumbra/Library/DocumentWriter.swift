import Darwin
import Foundation

/// Errors thrown by ``DocumentWriter`` and the public save APIs built on it.
public enum DocumentWriteError: Error, Equatable {
    /// The write task was cancelled before `rename`.
    case cancelled
    /// Retained for source compatibility; every encoding ``TextFileEncoding`` offers can be written.
    case unsupportedEncoding
    /// The text holds characters the chosen encoding cannot represent. Nothing was written.
    case unrepresentableCharacters
    /// Save-as was required and no destination URL was provided.
    case noDestination
    /// A file-backed document had no live buffer to write.
    case bufferUnavailable
    /// The document's file is there but could not be read when its tab was restored, so the buffer
    /// does not hold the file's text (``WorkbenchDocument/isContentUnavailable``). Nothing was written.
    case contentNotLoaded
    /// A POSIX I/O step failed for a reason none of the cases below names. The destination is
    /// unchanged if `rename` did not run.
    case ioFailure
    /// The destination file is not writable and ``DocumentWriteOptions/overwritesReadOnlyFile``
    /// was false. Nothing was written.
    case readOnlyFile
    /// The folder, or the file's flags, do not allow the write (`EACCES`, `EPERM`).
    case permissionDenied
    /// The volume is mounted read-only (`EROFS`).
    case readOnlyVolume
    /// The volume or the user's quota is full (`ENOSPC`, `EDQUOT`). The destination is unchanged.
    case diskFull
    /// The buffer holds a lone surrogate, or a U+FFFD the editor introduced by splitting a
    /// character. Nothing was written. A U+FFFD that was already in the file, or that the user
    /// typed, is not this case.
    case corruptText
}

/// What ``DocumentWriter`` needs to know about the buffer beyond the bytes it would encode.
///
/// A lone surrogate is visible in the live `NSString` and becomes U+FFFD only once that string
/// is bridged for writing, so the check has to happen before the bridge. `editorIntroducedReplacementCharacters`
/// counts U+FFFD the editor itself created; a U+FFFD the file or the user supplied stays at zero.
struct DocumentTextIntegrity: Sendable, Equatable {
    var containsUnpairedSurrogate: Bool
    var editorIntroducedReplacementCharacters: Int

    var blocksSave: Bool {
        containsUnpairedSurrogate || editorIntroducedReplacementCharacters > 0
    }

    static let clean = DocumentTextIntegrity(
        containsUnpairedSurrogate: false,
        editorIntroducedReplacementCharacters: 0
    )
}

public struct DocumentWriteOptions: Sendable, Equatable {
    public var encoding: String.Encoding = .utf8
    /// Writes the encoding's byte-order mark first (UTF-8 with BOM, UTF-16).
    public var byteOrderMark: Bool = false
    /// Reserved; v1 always writes atomically.
    public var atomic: Bool = true
    /// Replaces a destination the user may not write (for example mode `0444`). When false the
    /// write throws ``DocumentWriteError/readOnlyFile`` instead, since the atomic rename would
    /// otherwise succeed whenever the folder is writable.
    public var overwritesReadOnlyFile: Bool = false
    /// Drops trailing whitespace on each line before the bytes are written. Set from EditorConfig.
    public var trimTrailingWhitespace: Bool = false
    /// Appends a line break when the buffer does not already end in one.
    public var insertFinalNewline: Bool = false
    /// Rewrites every line ending to this value. Nil keeps the buffer's endings.
    public var lineEndingOverride: LineEnding? = nil

    public init(
        encoding: String.Encoding = .utf8,
        byteOrderMark: Bool = false,
        atomic: Bool = true,
        overwritesReadOnlyFile: Bool = false,
        trimTrailingWhitespace: Bool = false,
        insertFinalNewline: Bool = false,
        lineEndingOverride: LineEnding? = nil
    ) {
        self.encoding = encoding
        self.byteOrderMark = byteOrderMark
        self.atomic = atomic
        self.overwritesReadOnlyFile = overwritesReadOnlyFile
        self.trimTrailingWhitespace = trimTrailingWhitespace
        self.insertFinalNewline = insertFinalNewline
        self.lineEndingOverride = lineEndingOverride
    }

    public init(_ encoding: TextFileEncoding, atomic: Bool = true, overwritesReadOnlyFile: Bool = false) {
        self.init(encoding: encoding.encoding, byteOrderMark: encoding.byteOrderMark, atomic: atomic, overwritesReadOnlyFile: overwritesReadOnlyFile)
    }

    /// True when the encoding fields are the defaults, which a document save reads as "the
    /// encoding the file was opened in".
    var hasDefaultEncoding: Bool { encoding == .utf8 && !byteOrderMark }

    /// True when the file's bytes are exactly the buffer's UTF-8, so offsets in the file equal
    /// offsets in the buffer and the buffer can be re-based on the written file.
    var isPlainUTF8: Bool { encoding == .utf8 && !byteOrderMark }

    /// True when an EditorConfig on-save rule is set, so the written text may differ from the buffer.
    public var hasSaveTransforms: Bool {
        trimTrailingWhitespace || insertFinalNewline || lineEndingOverride != nil
    }

    /// These options without the on-save rules, for a save that already applied them to the buffer.
    public func withoutSaveTransforms() -> DocumentWriteOptions {
        var options = self
        options.trimTrailingWhitespace = false
        options.insertFinalNewline = false
        options.lineEndingOverride = nil
        return options
    }
}

public struct DocumentWriteResult: Sendable, Equatable {
    public var wroteBytes: Int64
    /// `true` iff the live buffer was still the snapshot we wrote (same `StringView` instance
    /// and unchanged `contentGeneration`). Hosts **must** read this (or `WorkbenchDocument.isDirty`)
    /// — a throwing-void success does not mean the buffer is on disk.
    public var generationMatched: Bool
    public var compacted: Bool
    /// `true` when an on-save rule (``DocumentWriteOptions/hasSaveTransforms``) changed the text on
    /// the way out, so the file is not the buffer's text even when ``generationMatched`` is true.
    /// The buffer was not re-based on the file. ``WorkbenchDocument/save(from:to:options:progress:)``
    /// applies the rules to a live ``TextView`` first, so this stays false there.
    public var savedTextDiffersFromBuffer: Bool

    public init(wroteBytes: Int64, generationMatched: Bool, compacted: Bool, savedTextDiffersFromBuffer: Bool = false) {
        self.wroteBytes = wroteBytes
        self.generationMatched = generationMatched
        self.compacted = compacted
        self.savedTextDiffersFromBuffer = savedTextDiffersFromBuffer
    }
}

struct DocumentWriteFooter: Sendable {
    var utf8Length: Int
    var utf16Length: Int
    /// Concatenated-byte count; CRLF = 1. Not the sum of per-piece `lineFeedCount`.
    var lineFeedCount: Int
    var checkpoints: [UTF8DocumentScanner.Checkpoint]
    /// An on-save rule changed the text, so these counts describe the file, not the buffer.
    var transformedText = false
    /// A private mapping of the bytes these counts describe, when the write was asked for one. It is
    /// taken from the staged file before it is published: the destination itself can be rewritten by
    /// another program the moment the save lands, and offsets into someone else's bytes would corrupt
    /// the buffer or read past the end of the mapping.
    var mapping: FileMapping?
}

/// Runs on the writer's thread when the new bytes are complete and nothing has touched the
/// destination yet: `staged` holds exactly what is about to become `destination`. Throwing stops the
/// save and leaves the destination as it was, and the error reaches the caller of the save.
///
/// A host uses it to compare the destination with what it last saw there, as late as possible: a
/// check made before the write starts misses whatever another program does while it runs.
public typealias DocumentWriteCommitCheck = @Sendable (_ staged: URL, _ destination: URL) throws -> Void

enum DocumentWriteSource: Sendable {
    case contiguous(String)
    case pieceTree(PieceTreeContentSnapshot)
}

/// Streams UTF-8 to a temp file in the destination directory, then `fsync` + `rename`.
enum DocumentWriter {
    /// Test-only. When non-nil, `write` throws `.ioFailure` after this many bytes and unlinks the temp.
    nonisolated(unsafe) static var debugFailAfterBytes: Int?

    private static let writeChunkSize = 64 * 1024

    static func write(
        _ source: DocumentWriteSource,
        to url: URL,
        options: DocumentWriteOptions = .init(),
        integrity: DocumentTextIntegrity = .clean,
        mapsResult: Bool = false,
        beforeCommit: DocumentWriteCommitCheck? = nil,
        progress: (@Sendable (Int64, Int64) -> Void)? = nil
    ) throws -> DocumentWriteFooter {
        // Before the temp file exists. A refused save must not leave a partial file behind,
        // and must not turn a lone surrogate into U+FFFD on disk.
        if integrity.blocksSave {
            throw DocumentWriteError.corruptText
        }
        let (source, transformed) = applyingSaveTransforms(source, options: options)
        var footer = try PenumbraSignposts.interval("DocumentWriter.write") {
            try writeUTF8(
                source, to: resolvingSymbolicLink(url), options: options,
                mapsResult: mapsResult, beforeCommit: beforeCommit, progress: progress
            )
        }
        footer.transformedText = transformed
        return footer
    }

    /// Applies EditorConfig's on-save rules. Skipped when none are set, so a normal save still
    /// streams a piece tree without copying it.
    private static func applyingSaveTransforms(
        _ source: DocumentWriteSource,
        options: DocumentWriteOptions
    ) -> (source: DocumentWriteSource, transformed: Bool) {
        guard options.hasSaveTransforms else {
            return (source, false)
        }
        let text: String
        switch source {
        case .contiguous(let string):
            text = string
        case .pieceTree(let snapshot):
            text = DocumentTextExport(snapshot: snapshot, fallback: "").materializeUTF16Text()
        }
        let transformed = EditorConfig.transformForSave(
            text,
            trimTrailingWhitespace: options.trimTrailingWhitespace,
            insertFinalNewline: options.insertFinalNewline,
            lineEnding: options.lineEndingOverride
        )
        return (.contiguous(transformed), transformed != text)
    }

    /// The file a save through `url` must replace. `rename` over a symbolic link replaces the
    /// link itself, so a link is followed to its target (one that does not exist yet is created).
    static func resolvingSymbolicLink(_ url: URL) -> URL {
        var status = stat()
        let isLink = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return false }
            return lstat(path, &status) == 0 && (status.st_mode & S_IFMT) == S_IFLNK
        }
        guard isLink else {
            return url
        }
        if let resolved = realpath(url.path, nil) {
            defer { free(resolved) }
            return URL(fileURLWithPath: String(cString: resolved))
        }
        guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path) else {
            return url
        }
        if target.hasPrefix("/") {
            return URL(fileURLWithPath: target)
        }
        return url.deletingLastPathComponent().appendingPathComponent(target).standardizedFileURL
    }

    // swiftlint:disable:next function_parameter_count
    private static func writeUTF8(
        _ source: DocumentWriteSource,
        to url: URL,
        options: DocumentWriteOptions,
        mapsResult: Bool,
        beforeCommit: DocumentWriteCommitCheck?,
        progress: (@Sendable (Int64, Int64) -> Void)?
    ) throws -> DocumentWriteFooter {
        // Another encoding is produced up front, so a character it cannot hold fails before any
        // file is touched.
        let transcoded = options.encoding == .utf8 ? nil : try transcode(source, options: options)
        try checkInterrupted(written: 0)
        if !options.overwritesReadOnlyFile {
            try checkWritable(url)
        }

        let directory = url.deletingLastPathComponent()
        let created: (path: String, fd: Int32)
        do {
            created = try createTemp(inDirectory: directory, destName: url.lastPathComponent)
        } catch DocumentWriteError.permissionDenied, DocumentWriteError.readOnlyVolume {
            // The file itself can be writable when its folder is not (mode 755 directory, 644 file
            // owned by the user is the common case; a directory the user cannot create in). A sibling
            // temp cannot be created there. Write the bytes in the temporary directory and copy them
            // onto the destination when that file is writable.
            guard canWriteExistingFile(url) else { throw DocumentWriteError.permissionDenied }
            return try writeViaTemporaryDirectory(
                source, to: url, options: options, transcoded: transcoded,
                mapsResult: mapsResult, beforeCommit: beforeCommit, progress: progress
            )
        }
        var fd = created.fd
        let tempPath = created.path
        var committed = false
        defer {
            if fd >= 0 {
                close(fd)
                fd = -1
            }
            if !committed {
                unlink(tempPath)
            }
        }

        var written: Int64 = 0
        var footer = FooterAccumulator()
        if let transcoded {
            try transcoded.withUnsafeBytes { buffer in
                let total = Int64(buffer.count)
                progress?(0, total)
                try streamBytes(buffer, fd: fd, written: &written, total: total, footer: &footer, progress: progress)
            }
        } else {
            if options.byteOrderMark, let mark = TextFileEncoding.byteOrderMark(for: options.encoding) {
                try mark.withUnsafeBytes { buffer in
                    try streamBytes(
                        buffer, fd: fd, written: &written, total: Int64(buffer.count), footer: &footer, progress: nil
                    )
                }
            }
            try streamUTF8(source, fd: fd, written: &written, footer: &footer, progress: progress)
        }

        try applyMetadata(to: fd, tempPath: tempPath, destination: url)
        if fsync(fd) != 0 {
            throw failure(errno)
        }
        if close(fd) != 0 {
            fd = -1
            throw failure(errno)
        }
        fd = -1

        let staged = URL(fileURLWithPath: tempPath)
        let mapping = mapsResult ? FileMapping.openPrivateClone(of: staged) : nil
        try checkInterrupted(written: written)
        try beforeCommit?(staged, url)

        var renameError: Int32 = 0
        let renamed = url.withUnsafeFileSystemRepresentation { dest -> Bool in
            guard let dest else {
                return false
            }
            return tempPath.withCString { src in
                let succeeded = rename(src, dest) == 0
                if !succeeded { renameError = errno }
                return succeeded
            }
        }
        guard renamed else {
            throw failure(renameError)
        }
        committed = true
        fsyncDirectory(directory)

        if written == 0 {
            progress?(0, 0)
        }
        return footer.finish(mapping: mapping)
    }

    /// Streams the buffer's own UTF-8 bytes.
    private static func streamUTF8(
        _ source: DocumentWriteSource,
        fd: Int32,
        written: inout Int64,
        footer: inout FooterAccumulator,
        progress: (@Sendable (Int64, Int64) -> Void)?
    ) throws {
        switch source {
        case .contiguous(var string):
            try string.withUTF8 { buffer in
                let total = Int64(buffer.count)
                progress?(0, total)
                try streamBytes(
                    UnsafeRawBufferPointer(buffer),
                    fd: fd,
                    written: &written,
                    total: total,
                    footer: &footer,
                    progress: progress
                )
            }
        case .pieceTree(let snapshot):
            let total = Int64(snapshot.utf8Length)
            progress?(0, total)
            for piece in snapshot.pieces {
                try checkInterrupted(written: written)
                try snapshot.withUTF8(of: piece) { bytes in
                    try streamBytes(
                        bytes,
                        fd: fd,
                        written: &written,
                        total: total,
                        footer: &footer,
                        progress: progress
                    )
                }
            }
        }
    }

    /// The whole output for a non-UTF-8 encoding, byte-order mark included.
    private static func transcode(_ source: DocumentWriteSource, options: DocumentWriteOptions) throws -> Data {
        let string: String
        switch source {
        case .contiguous(let text):
            string = text
        case .pieceTree(let snapshot):
            var utf8 = Data(capacity: snapshot.utf8Length)
            for piece in snapshot.pieces {
                try checkInterrupted(written: Int64(utf8.count))
                snapshot.withUTF8(of: piece) { utf8.append(contentsOf: $0) }
            }
            string = String(decoding: utf8, as: UTF8.self)
        }
        guard var data = string.data(using: options.encoding, allowLossyConversion: false) else {
            throw DocumentWriteError.unrepresentableCharacters
        }
        if options.byteOrderMark, let mark = TextFileEncoding.byteOrderMark(for: options.encoding) {
            data.insert(contentsOf: mark, at: 0)
        }
        return data
    }

    private static func streamBytes(
        _ bytes: UnsafeRawBufferPointer,
        fd: Int32,
        written: inout Int64,
        total: Int64,
        footer: inout FooterAccumulator,
        progress: (@Sendable (Int64, Int64) -> Void)?
    ) throws {
        var offset = 0
        while offset < bytes.count {
            try checkInterrupted(written: written)
            var chunk = min(writeChunkSize, bytes.count - offset)
            if let limit = debugFailAfterBytes {
                let allowed = Int64(limit) - written
                if allowed <= 0 {
                    throw DocumentWriteError.ioFailure
                }
                chunk = min(chunk, Int(allowed))
            }
            let end = offset + chunk
            let slice = UnsafeRawBufferPointer(rebasing: bytes[offset..<end])
            try writeAll(fd: fd, bytes: slice)
            footer.consume(slice)
            written += Int64(chunk)
            offset = end
            progress?(written, total)
            if let limit = debugFailAfterBytes, written >= Int64(limit) {
                throw DocumentWriteError.ioFailure
            }
        }
    }

    private static func writeAll(fd: Int32, bytes: UnsafeRawBufferPointer) throws {
        guard let base = bytes.baseAddress else {
            if bytes.count == 0 {
                return
            }
            throw DocumentWriteError.ioFailure
        }
        var offset = 0
        while offset < bytes.count {
            if Task.isCancelled {
                throw DocumentWriteError.cancelled
            }
            let n = Darwin.write(fd, base + offset, bytes.count - offset)
            if n < 0 {
                if errno == EINTR {
                    continue
                }
                throw failure(errno)
            }
            if n == 0 {
                throw DocumentWriteError.ioFailure
            }
            offset += n
        }
    }

    private static func checkInterrupted(written: Int64) throws {
        if Task.isCancelled {
            throw DocumentWriteError.cancelled
        }
        if let limit = debugFailAfterBytes, written >= Int64(limit) {
            throw DocumentWriteError.ioFailure
        }
    }

    /// True when `url` is an existing file the process may write. A missing path is not: creating
    /// it still needs a writable directory.
    private static func canWriteExistingFile(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            return false
        }
        return url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return false }
            return access(path, W_OK) == 0
        }
    }

    /// Writes to a temp file outside the destination directory, then copies the bytes over `url`.
    /// Used when the destination file is writable and its directory is not.
    private static func writeViaTemporaryDirectory(
    // swiftlint:disable:previous function_parameter_count
        _ source: DocumentWriteSource,
        to url: URL,
        options: DocumentWriteOptions,
        transcoded: Data?,
        mapsResult: Bool,
        beforeCommit: DocumentWriteCommitCheck?,
        progress: (@Sendable (Int64, Int64) -> Void)?
    ) throws -> DocumentWriteFooter {
        let created = try createTemp(
            inDirectory: FileManager.default.temporaryDirectory,
            destName: url.lastPathComponent
        )
        var fd = created.fd
        let tempPath = created.path
        defer {
            if fd >= 0 {
                close(fd)
            }
            unlink(tempPath)
        }
        var written: Int64 = 0
        var footer = FooterAccumulator()
        if let transcoded {
            try transcoded.withUnsafeBytes { buffer in
                let total = Int64(buffer.count)
                progress?(0, total)
                try streamBytes(buffer, fd: fd, written: &written, total: total, footer: &footer, progress: progress)
            }
        } else {
            if options.byteOrderMark, let mark = TextFileEncoding.byteOrderMark(for: options.encoding) {
                try mark.withUnsafeBytes { buffer in
                    try streamBytes(
                        buffer, fd: fd, written: &written, total: Int64(buffer.count), footer: &footer, progress: nil
                    )
                }
            }
            try streamUTF8(source, fd: fd, written: &written, footer: &footer, progress: progress)
        }
        try applyMetadata(to: fd, tempPath: tempPath, destination: url)
        if fsync(fd) != 0 {
            throw failure(errno)
        }
        if close(fd) != 0 {
            fd = -1
            throw failure(errno)
        }
        fd = -1
        let staged = URL(fileURLWithPath: tempPath)
        let mapping = mapsResult ? FileMapping.openPrivateClone(of: staged) : nil
        try checkInterrupted(written: written)
        try beforeCommit?(staged, url)
        try replaceFileContents(of: url, withFileAt: tempPath)
        if written == 0 {
            progress?(0, 0)
        }
        return footer.finish(mapping: mapping)
    }

    /// Test-only. When non-nil, copying the new bytes over the destination in
    /// ``replaceFileContents(of:withFileAt:)`` fails with `.diskFull` after this many bytes.
    nonisolated(unsafe) static var debugFailInPlaceCopyAfterBytes: Int?

    /// Copies `tempPath` over an existing writable file and truncates it to the new length.
    ///
    /// This path cannot rename, so it is not atomic on its own. To keep the promise that a failed
    /// save leaves the destination unchanged, the original bytes are first copied to a backup in
    /// the temporary directory and the volume's free space is checked; nothing touches the
    /// destination until both succeed. If the copy then fails, the original is copied back. If
    /// even that fails, the backup is left in the temporary directory instead of being deleted.
    private static func replaceFileContents(of destination: URL, withFileAt tempPath: String) throws {
        let destFD = destination.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return open(path, O_RDWR | O_CLOEXEC)
        }
        guard destFD >= 0 else { throw failure(errno) }
        defer { close(destFD) }
        let sourceFD = tempPath.withCString { open($0, O_RDONLY | O_CLOEXEC) }
        guard sourceFD >= 0 else { throw failure(errno) }
        defer { close(sourceFD) }

        var destStatus = stat()
        var sourceStatus = stat()
        guard fstat(destFD, &destStatus) == 0, fstat(sourceFD, &sourceStatus) == 0 else { throw failure(errno) }
        let growth = Int64(sourceStatus.st_size) - Int64(destStatus.st_size)
        if growth > 0 {
            var volume = statfs()
            if fstatfs(destFD, &volume) == 0,
               Int64(volume.f_bavail) * Int64(volume.f_bsize) < growth {
                throw DocumentWriteError.diskFull
            }
        }

        let backup = try createTemp(
            inDirectory: FileManager.default.temporaryDirectory,
            destName: destination.lastPathComponent + ".backup"
        )
        var keepBackup = false
        defer {
            close(backup.fd)
            if !keepBackup { unlink(backup.path) }
        }
        let backupReadFD = backup.path.withCString { open($0, O_RDONLY | O_CLOEXEC) }
        guard backupReadFD >= 0 else { throw failure(errno) }
        defer { close(backupReadFD) }
        try copyContents(from: destFD, to: backup.fd, failAfter: nil)

        do {
            try copyContents(from: sourceFD, to: destFD, failAfter: debugFailInPlaceCopyAfterBytes)
        } catch {
            do {
                try copyContents(from: backupReadFD, to: destFD, failAfter: nil)
            } catch {
                keepBackup = true
            }
            throw error
        }
    }

    /// Replaces everything in `destFD` with everything in `sourceFD`: both are read and written
    /// from offset 0, then `destFD` is truncated to the copied length and synced.
    private static func copyContents(from sourceFD: Int32, to destFD: Int32, failAfter limit: Int?) throws {
        guard lseek(sourceFD, 0, SEEK_SET) == 0, lseek(destFD, 0, SEEK_SET) == 0 else { throw failure(errno) }
        var buffer = [UInt8](repeating: 0, count: writeChunkSize)
        var written: Int64 = 0
        while true {
            let count = buffer.withUnsafeMutableBytes { read(sourceFD, $0.baseAddress, $0.count) }
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                throw failure(errno)
            }
            var sent = 0
            while sent < count {
                var chunk = count - sent
                if let limit {
                    let allowed = Int64(limit) - written - Int64(sent)
                    if allowed <= 0 { throw DocumentWriteError.diskFull }
                    chunk = min(chunk, Int(allowed))
                }
                let wrote = buffer.withUnsafeBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return -1 }
                    return Darwin.write(destFD, base.advanced(by: sent), chunk)
                }
                if wrote < 0 {
                    if errno == EINTR { continue }
                    throw failure(errno)
                }
                if wrote == 0 {
                    throw DocumentWriteError.ioFailure
                }
                sent += wrote
            }
            written += Int64(count)
        }
        if ftruncate(destFD, off_t(written)) != 0 {
            throw failure(errno)
        }
        if fsync(destFD) != 0 {
            throw failure(errno)
        }
    }

    /// The staged file's name: the destination's, marked, and cut so that the whole stays within the
    /// 255 bytes a file name may have. Without the cut a file whose own name is long could be opened
    /// but never saved.
    static func stagedName(for destName: String) -> String {
        let mark = ".penumbra-\(UUID().uuidString).tmp"
        let room = 255 - 1 - mark.utf8.count
        var kept = destName
        while kept.utf8.count > room { kept.removeLast() }
        return ".\(kept)\(mark)"
    }

    private static func createTemp(inDirectory directory: URL, destName: String) throws -> (path: String, fd: Int32) {
        for _ in 0..<8 {
            let name = stagedName(for: destName)
            let url = directory.appendingPathComponent(name)
            let fd = url.withUnsafeFileSystemRepresentation { path -> Int32 in
                guard let path else {
                    return -1
                }
                return open(path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
            }
            if fd >= 0 {
                guard let path = url.withUnsafeFileSystemRepresentation({ $0.map(String.init(cString:)) }) else {
                    close(fd)
                    throw DocumentWriteError.ioFailure
                }
                return (path, fd)
            }
            if errno != EEXIST {
                throw failure(errno)
            }
        }
        throw DocumentWriteError.ioFailure
    }

    private static func failure(_ code: Int32) -> DocumentWriteError {
        switch code {
        case EACCES, EPERM: .permissionDenied
        case EROFS: .readOnlyVolume
        case ENOSPC, EDQUOT: .diskFull
        default: .ioFailure
        }
    }

    /// Throws ``DocumentWriteError/readOnlyFile`` for an existing destination the user may not
    /// write. A missing file is fine: the save creates it.
    private static func checkWritable(_ url: URL) throws {
        var code: Int32 = 0
        let writable = url.withUnsafeFileSystemRepresentation { path -> Bool in
            guard let path else { return true }
            if access(path, W_OK) == 0 { return true }
            code = errno
            return false
        }
        guard !writable else { return }
        switch code {
        case ENOENT: return
        case EACCES, EPERM: throw DocumentWriteError.readOnlyFile
        default: throw failure(code)
        }
    }

    private static func applyMetadata(to fd: Int32, tempPath: String, destination url: URL) throws {
        var status = stat()
        let existed = url.withUnsafeFileSystemRepresentation { path -> Bool in
            guard let path else {
                return false
            }
            return lstat(path, &status) == 0
        }
        if existed {
            if fchmod(fd, status.st_mode & ~S_IFMT) != 0 {
                throw DocumentWriteError.ioFailure
            }
            _ = fchown(fd, status.st_uid, status.st_gid)
            try url.withUnsafeFileSystemRepresentation { destPath in
                guard let destPath else {
                    throw DocumentWriteError.ioFailure
                }
                try tempPath.withCString { tempC in
                    copyXattrs(from: destPath, to: tempC)
                    try copyACL(from: destPath, to: tempC)
                }
            }
        } else {
            let mode = try umaskAdjustedNewFileMode(inDirectory: url.deletingLastPathComponent())
            if fchmod(fd, mode) != 0 {
                throw DocumentWriteError.ioFailure
            }
        }
    }

    /// `open(O_CREAT, 0o666)` applies umask without mutating the process-global mask.
    private static func umaskAdjustedNewFileMode(inDirectory directory: URL) throws -> mode_t {
        let probeURL = directory.appendingPathComponent(".penumbra-umask-\(UUID().uuidString).tmp")
        let fd = probeURL.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else {
                return -1
            }
            return open(path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o666)
        }
        guard fd >= 0 else {
            throw DocumentWriteError.ioFailure
        }
        defer {
            close(fd)
            probeURL.withUnsafeFileSystemRepresentation { path in
                if let path {
                    unlink(path)
                }
            }
        }
        var status = stat()
        guard fstat(fd, &status) == 0 else {
            throw DocumentWriteError.ioFailure
        }
        return status.st_mode & ~S_IFMT
    }

    /// Resource forks (`com.apple.ResourceFork`) and `st_birthtime` are not preserved.
    private static func copyXattrs(from source: UnsafePointer<CChar>, to destination: UnsafePointer<CChar>) {
        let listed = listxattr(source, nil, 0, 0)
        guard listed > 0 else {
            return
        }
        var names = [CChar](repeating: 0, count: listed)
        guard listxattr(source, &names, names.count, 0) > 0 else {
            return
        }
        names.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else {
                return
            }
            var offset = 0
            while offset < buffer.count {
                let name = String(cString: base + offset)
                offset += name.utf8.count + 1
                if name.isEmpty || name == "com.apple.ResourceFork" {
                    continue
                }
                let valueSize = getxattr(source, name, nil, 0, 0, 0)
                guard valueSize >= 0 else {
                    continue
                }
                if valueSize == 0 {
                    _ = setxattr(destination, name, UnsafeRawPointer(bitPattern: 1), 0, 0, 0)
                    continue
                }
                var value = [UInt8](repeating: 0, count: valueSize)
                guard getxattr(source, name, &value, value.count, 0, 0) >= 0 else {
                    continue
                }
                _ = setxattr(destination, name, value, value.count, 0, 0)
            }
        }
    }

    private static func copyACL(from source: UnsafePointer<CChar>, to destination: UnsafePointer<CChar>) throws {
        guard let acl = acl_get_file(source, ACL_TYPE_EXTENDED) else {
            return
        }
        defer {
            acl_free(UnsafeMutableRawPointer(acl))
        }
        if acl_set_file(destination, ACL_TYPE_EXTENDED, acl) != 0 {
            throw DocumentWriteError.ioFailure
        }
    }

    private static func fsyncDirectory(_ directory: URL) {
        let dirFd = directory.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else {
                return -1
            }
            return open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        }
        guard dirFd >= 0 else {
            return
        }
        _ = fsync(dirFd)
        close(dirFd)
    }
}

/// Incremental copy of ``UTF8DocumentScanner/scan`` so CRLF / UTF-8 splits across pieces stay correct.
private struct FooterAccumulator {
    private var utf8Length = 0
    private var utf16Length = 0
    private var lineFeedCount = 0
    private var checkpoints: [UTF8DocumentScanner.Checkpoint] = [
        UTF8DocumentScanner.Checkpoint(utf8Offset: 0, utf16Offset: 0, lineCount: 0)
    ]
    private var pending: [UInt8] = []

    mutating func consume(_ bytes: UnsafeRawBufferPointer) {
        walk(bytes, eof: false)
    }

    mutating func finish(mapping: FileMapping? = nil) -> DocumentWriteFooter {
        if !pending.isEmpty {
            let leftover = pending
            pending.removeAll(keepingCapacity: true)
            leftover.withUnsafeBytes { walk($0, eof: true) }
        }
        return DocumentWriteFooter(
            utf8Length: utf8Length,
            utf16Length: utf16Length,
            lineFeedCount: lineFeedCount,
            checkpoints: checkpoints,
            mapping: mapping
        )
    }

    private mutating func walk(_ bytes: UnsafeRawBufferPointer, eof: Bool) {
        var offset = 0
        func available() -> Int {
            pending.count + (bytes.count - offset)
        }
        func peek(_ ahead: Int) -> UInt8? {
            if ahead < pending.count {
                return pending[ahead]
            }
            let index = offset + (ahead - pending.count)
            guard index < bytes.count else {
                return nil
            }
            return bytes[index]
        }
        func consumeBytes(_ count: Int) {
            var remaining = count
            if remaining > 0, !pending.isEmpty {
                let fromPending = min(remaining, pending.count)
                pending.removeFirst(fromPending)
                remaining -= fromPending
            }
            offset += remaining
            utf8Length += count
        }

        while available() > 0 {
            if utf8Length - checkpoints[checkpoints.count - 1].utf8Offset >= UTF8DocumentScanner.checkpointStride {
                checkpoints.append(
                    UTF8DocumentScanner.Checkpoint(
                        utf8Offset: utf8Length,
                        utf16Offset: utf16Length,
                        lineCount: lineFeedCount
                    )
                )
            }
            guard let lead = peek(0) else {
                break
            }
            if let token = Self.token(lead: lead, available: available(), peek: peek, eof: eof) {
                utf16Length += token.utf16
                lineFeedCount += token.feeds
                consumeBytes(token.advance)
            } else {
                break
            }
        }

        if offset < bytes.count || !pending.isEmpty {
            var leftover = pending
            leftover.reserveCapacity(pending.count + (bytes.count - offset))
            if offset < bytes.count {
                leftover.append(contentsOf: bytes[offset..<bytes.count])
            }
            pending = leftover
        } else {
            pending.removeAll(keepingCapacity: true)
        }
    }

    private static func token(
        lead: UInt8,
        available: Int,
        peek: (Int) -> UInt8?,
        eof: Bool
    ) -> (advance: Int, utf16: Int, feeds: Int)? {
        if lead == 0x0A {
            return (1, 1, 1)
        }
        if lead == 0x0D {
            if available < 2 {
                return eof ? (1, 1, 1) : nil
            }
            if peek(1) == 0x0A {
                return (2, 2, 1)
            }
            return (1, 1, 1)
        }
        if lead == 0xC2 {
            if available < 2 {
                return eof ? (1, 1, 0) : nil
            }
            if peek(1) == 0x85 {
                return (2, 1, 1)
            }
            return (2, 1, 0)
        }
        if lead == 0xE2 {
            if available < 3 {
                return eof ? (min(3, available), 1, 0) : nil
            }
            if peek(1) == 0x80, let third = peek(2), third == 0xA8 || third == 0xA9 {
                return (3, 1, 1)
            }
            return (3, 1, 0)
        }
        let needed: Int
        let units: Int
        if lead < 0x80 {
            needed = 0
            units = 1
        } else if lead < 0xC0 {
            needed = 0
            units = 1
        } else if lead < 0xE0 {
            needed = 1
            units = 1
        } else if lead < 0xF0 {
            needed = 2
            units = 1
        } else if lead < 0xF8 {
            needed = 3
            units = 2
        } else {
            needed = 0
            units = 1
        }
        let size = 1 + needed
        if available < size {
            return eof ? (available, units, 0) : nil
        }
        return (size, units, 0)
    }
}

/// FIFO lock held for the whole `snapshot → write → compact` interval of ``TextView/write``.
final class DocumentWriteLock: @unchecked Sendable {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private let mutex = NSLock()
    private var isLocked = false
    private var waiters: [Waiter] = []

    func acquire() async throws {
        let id = UUID()
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    mutex.lock()
                    if Task.isCancelled {
                        mutex.unlock()
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    if !isLocked {
                        isLocked = true
                        mutex.unlock()
                        continuation.resume()
                        return
                    }
                    waiters.append(Waiter(id: id, continuation: continuation))
                    if Task.isCancelled {
                        if let index = waiters.firstIndex(where: { $0.id == id }) {
                            waiters.remove(at: index)
                            mutex.unlock()
                            continuation.resume(throwing: CancellationError())
                            return
                        }
                    }
                    mutex.unlock()
                }
            } onCancel: { [id] in
                self.cancelWaiter(id: id)
            }
        } catch is CancellationError {
            throw DocumentWriteError.cancelled
        }
    }

    func release() {
        mutex.lock()
        if waiters.isEmpty {
            isLocked = false
            mutex.unlock()
        } else {
            let next = waiters.removeFirst()
            mutex.unlock()
            next.continuation.resume()
        }
    }

    private func cancelWaiter(id: UUID) {
        mutex.lock()
        if let index = waiters.firstIndex(where: { $0.id == id }) {
            let waiter = waiters.remove(at: index)
            mutex.unlock()
            waiter.continuation.resume(throwing: CancellationError())
        } else {
            mutex.unlock()
        }
    }
}

extension DocumentWriter {
    /// Off-main write that inherits cancellation from the calling task.
    static func writeCooperatively(
        _ source: DocumentWriteSource,
        to url: URL,
        options: DocumentWriteOptions = .init(),
        integrity: DocumentTextIntegrity = .clean,
        beforeCommit: DocumentWriteCommitCheck? = nil,
        progress: (@Sendable (Int64, Int64) -> Void)? = nil
    ) async throws -> DocumentWriteFooter {
        let writer = Task.detached(priority: .userInitiated) {
            try DocumentWriter.write(
                source, to: url, options: options, integrity: integrity, beforeCommit: beforeCommit, progress: progress
            )
        }
        do {
            return try await withTaskCancellationHandler {
                try await writer.value
            } onCancel: {
                writer.cancel()
            }
        } catch is CancellationError {
            throw DocumentWriteError.cancelled
        }
    }
}

extension DocumentWriteError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .cancelled: "The save was cancelled."
        case .unsupportedEncoding: "That text encoding is not supported."
        case .unrepresentableCharacters: "The text contains characters the chosen encoding cannot represent."
        case .noDestination: "There is no file to save to."
        case .bufferUnavailable: "The document's text is not available."
        case .contentNotLoaded:
            """
                The file could not be read when its tab was reopened, so saving would replace its contents. Reload it \
                from disk, or save under another name.
                """
        case .ioFailure: "The file could not be written."
        case .readOnlyFile: "The file is read-only."
        case .permissionDenied: "You don't have permission to write the file there."
        case .readOnlyVolume: "The disk is read-only."
        case .diskFull: "There isn't enough free space on the disk to save the file."
        case .corruptText: "The text contains a broken character introduced by the editor. Nothing was written."
        }
    }
}
