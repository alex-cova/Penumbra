import Darwin
import Foundation
import Security

/// Shared constants for Umbra's IDE MCP Server and the `umbra-mcp` stdio bridge.
public enum UmbraMCPConstants {
    public static let serverName = "com.umbra.editor/ide"
    public static let serverTitle = "Umbra IDE"
    public static let serverDescription = "Live editor state, diagnostics, symbol intelligence, refactoring, and builds for Umbra."
    public static let endpointPath = "/mcp"
    public static let serverCardPath = "/mcp/server-card"
    public static let workspaceHeader = "X-Umbra-Workspace"
    public static let discoveryFileName = "mcp-server.json"
    public static let applicationSupportDirectoryName = "com.umbra.editor"
}

/// Written to `~/Library/Application Support/com.umbra.editor/mcp-server.json` (mode `0600`)
/// while Umbra's IDE MCP server is listening on loopback so `umbra-mcp` can discover the port
/// and Bearer token without user configuration.
public struct UmbraMCPEndpointDescriptor: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 1

    public var version: Int
    public var pid: Int32
    public var endpoint: String
    public var token: String
    public var startedAt: Date

    public init(
        version: Int = Self.currentSchemaVersion,
        pid: Int32 = ProcessInfo.processInfo.processIdentifier,
        endpoint: String,
        token: String,
        startedAt: Date = Date()
    ) {
        self.version = version
        self.pid = pid
        self.endpoint = endpoint
        self.token = token
        self.startedAt = Date(timeIntervalSince1970: floor(startedAt.timeIntervalSince1970))
    }

    public var endpointURL: URL? { URL(string: endpoint) }

    /// Best-effort liveness check for the Umbra process that wrote this descriptor.
    public var isProcessAlive: Bool {
        guard pid > 0 else { return false }
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }
}

public enum UmbraMCPDiscoveryStoreError: Error, LocalizedError, Equatable {
    case symlinkRefused(String)
    case randomBytesFailed(OSStatus)
    case writeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .symlinkRefused(let path): "Refused to read or write MCP discovery file through symlink: \(path)"
        case .randomBytesFailed(let status): "Failed to generate secure random MCP token (status \(status))."
        case .writeFailed(let detail): "Failed to write MCP discovery file: \(detail)"
        }
    }
}

public enum UmbraMCPDiscoveryStore {
    public static var defaultDirectoryURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent(UmbraMCPConstants.applicationSupportDirectoryName, isDirectory: true)
    }

    public static func defaultFileURL(directory: URL? = nil) -> URL {
        (directory ?? defaultDirectoryURL).appendingPathComponent(UmbraMCPConstants.discoveryFileName)
    }

    /// Generates a 256-bit cryptographically random URL-safe Bearer token.
    public static func generateToken() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else {
            throw UmbraMCPDiscoveryStoreError.randomBytesFailed(status)
        }
        return Data(bytes)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Constant-time comparison for Bearer token verification.
    public static func tokensEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for index in 0..<a.count {
            diff |= a[index] ^ b[index]
        }
        return diff == 0
    }

    /// Atomically writes the descriptor with `0600` permissions before it becomes visible at `fileURL`.
    public static func write(_ descriptor: UmbraMCPEndpointDescriptor, to fileURL: URL) throws {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try refuseSymlink(at: fileURL)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        let data = try encoder.encode(descriptor)

        let tempURL = directory.appendingPathComponent(".\(fileURL.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw UmbraMCPDiscoveryStoreError.writeFailed(String(cString: strerror(errno)))
        }

        var writeError: String?
        data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var offset = 0
            while offset < rawBuffer.count {
                let written = Darwin.write(fd, base.advanced(by: offset), rawBuffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    writeError = String(cString: strerror(errno))
                    break
                }
                offset += written
            }
        }
        let closeResult = close(fd)
        if let writeError {
            unlink(tempURL.path)
            throw UmbraMCPDiscoveryStoreError.writeFailed(writeError)
        }
        if closeResult != 0 {
            let reason = String(cString: strerror(errno))
            unlink(tempURL.path)
            throw UmbraMCPDiscoveryStoreError.writeFailed(reason)
        }

        guard rename(tempURL.path, fileURL.path) == 0 else {
            let reason = String(cString: strerror(errno))
            unlink(tempURL.path)
            throw UmbraMCPDiscoveryStoreError.writeFailed(reason)
        }
    }

    /// Reads the descriptor if it exists; returns `nil` when absent. Refuses symlinks.
    public static func read(from fileURL: URL) throws -> UmbraMCPEndpointDescriptor? {
        var st = stat()
        if lstat(fileURL.path, &st) != 0 {
            if errno == ENOENT { return nil }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        if (st.st_mode & S_IFMT) == S_IFLNK {
            throw UmbraMCPDiscoveryStoreError.symlinkRefused(fileURL.path)
        }
        let data = try Data(contentsOf: fileURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(UmbraMCPEndpointDescriptor.self, from: data)
    }

    /// Removes `fileURL`, optionally only when it was written by `matchingPID`.
    public static func remove(at fileURL: URL, matchingPID pid: Int32? = nil) {
        if let pid {
            guard let existing = try? read(from: fileURL), existing.pid == pid else { return }
        }
        try? FileManager.default.removeItem(at: fileURL)
    }

    private static func refuseSymlink(at url: URL) throws {
        var st = stat()
        if lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK {
            throw UmbraMCPDiscoveryStoreError.symlinkRefused(url.path)
        }
    }
}
