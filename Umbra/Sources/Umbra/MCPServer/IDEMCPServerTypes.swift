import Foundation

/// Opt-in mutating capabilities of Umbra's IDE MCP Server. Read-only tools are always available
/// while the server is running; editing files and running builds require explicit toggles.
struct IDEMCPServerPermissions: Sendable, Equatable {
    var allowEdits: Bool = false
    var allowBuilds: Bool = false
}

enum IDEMCPServerStatus: Sendable, Equatable {
    case stopped
    case running(port: Int, endpoint: String)
    case failed(String)

    var isRunning: Bool {
        if case .running = self { return true }
        return false
    }
}

enum IDEMCPWorkspaceError: Error, LocalizedError, Equatable, Sendable {
    case noWorkspaceOpen
    case workspaceNotFound(String, available: [String])
    case noProjectRoot(String)
    case invalidPath(String)
    case secretFileRefused(String)
    case writeProtected(String)
    case fileNotFound(String)
    case editFailed(String)
    case navigationUnavailable(String)
    case gitUnavailable(String)
    case buildUnavailable(String)
    case operationFailed(String)

    var errorDescription: String? {
        switch self {
        case .noWorkspaceOpen:
            "No Umbra workspace window is currently open."
        case .workspaceNotFound(let query, let available):
            available.isEmpty
                ? "Workspace '\(query)' was not found; no workspaces are open."
                : "Workspace '\(query)' was not found. Open workspaces: \(available.joined(separator: ", "))."
        case .noProjectRoot(let id):
            "Workspace '\(id)' has no open project folder."
        case .invalidPath(let reason):
            "Invalid project path: \(reason)"
        case .secretFileRefused(let path):
            "Refused to access protected secret file: \(path)"
        case .writeProtected(let path):
            "Refused to modify protected path: \(path)"
        case .fileNotFound(let path):
            "File not found: \(path)"
        case .editFailed(let reason):
            reason
        case .navigationUnavailable(let reason):
            reason
        case .gitUnavailable(let reason):
            reason
        case .buildUnavailable(let reason):
            reason
        case .operationFailed(let reason):
            reason
        }
    }
}

// MARK: - Structured Tool Payloads

struct IDEMCPWorkspaceSummary: Codable, Sendable, Equatable {
    var id: String
    var name: String
    var projectRoot: String?
    var isActive: Bool
    var activeFile: String?
    var openFileCount: Int
    var errorCount: Int
    var warningCount: Int
}

struct IDEMCPListWorkspacesOutput: Codable, Sendable, Equatable {
    var workspaces: [IDEMCPWorkspaceSummary]
}

struct IDEMCPSelectionInfo: Codable, Sendable, Equatable {
    var path: String
    var startLine: Int
    var endLine: Int
    var text: String
}

struct IDEMCPEditorState: Codable, Sendable, Equatable {
    var workspaceID: String
    var projectRoot: String?
    var activeFile: String?
    var selection: IDEMCPSelectionInfo?
    var openFiles: [String]
    var dirtyFiles: [String]
    var errorCount: Int
    var warningCount: Int
}

struct IDEMCPFileReadResult: Codable, Sendable, Equatable {
    var workspaceID: String
    var path: String
    var totalLines: Int
    var startLine: Int
    var endLine: Int
    var isDirty: Bool
    var content: String
}

struct IDEMCPDiagnosticItem: Codable, Sendable, Equatable {
    var path: String
    var line: Int
    var severity: String
    var source: String
    var message: String
}

struct IDEMCPDiagnosticsResult: Codable, Sendable, Equatable {
    var workspaceID: String
    var problems: [IDEMCPDiagnosticItem]
    var truncatedCount: Int
    var notes: [String]
}

struct IDEMCPSymbolHit: Codable, Sendable, Equatable {
    var name: String
    var qualifiedName: String
    var kind: String
    var path: String?
    var line: Int?
    var detail: String?
    var movedSinceIndexing: Bool
}

struct IDEMCPFindSymbolResult: Codable, Sendable, Equatable {
    var workspaceID: String
    var symbols: [IDEMCPSymbolHit]
    var indexingNote: String?
    var text: String
}

struct IDEMCPExploreSymbolResult: Codable, Sendable, Equatable {
    var workspaceID: String
    var name: String
    var text: String
}

struct IDEMCPLocationHit: Codable, Sendable, Equatable {
    var path: String?
    var line: Int
    var label: String
    var kind: String?
    var isAmbiguous: Bool
}

struct IDEMCPNavigationResult: Codable, Sendable, Equatable {
    var workspaceID: String
    var locations: [IDEMCPLocationHit]
    var text: String
}

struct IDEMCPHoverResult: Codable, Sendable, Equatable {
    var workspaceID: String
    var symbol: String
    var contents: String?
    var text: String
}

struct IDEMCPGitChangeItem: Codable, Sendable, Equatable {
    var path: String
    var indexStatus: String
    var worktreeStatus: String
    var isDirtyBuffer: Bool
}

struct IDEMCPGitStatusResult: Codable, Sendable, Equatable {
    var workspaceID: String
    var branch: String?
    var changes: [IDEMCPGitChangeItem]
    var dirtyOpenFiles: [String]
    var text: String
}

struct IDEMCPGitDiffResult: Codable, Sendable, Equatable {
    var workspaceID: String
    var diff: String
    var truncated: Bool
}

struct IDEMCPOpenFileResult: Codable, Sendable, Equatable {
    var workspaceID: String
    var path: String
    var line: Int?
    var column: Int?
}

struct IDEMCPEditReplacement: Codable, Sendable, Equatable {
    var oldText: String
    var newText: String
    var replaceAll: Bool?
}

struct IDEMCPEditFileResult: Codable, Sendable, Equatable {
    var workspaceID: String
    var path: String
    var replacementsApplied: Int
    var diagnosticsNote: String?
}

struct IDEMCPRenameResult: Codable, Sendable, Equatable {
    var workspaceID: String
    var symbol: String
    var newName: String
    var filesChanged: [String]
    var occurrencesRenamed: Int
    var skipped: [String]
    var text: String
}

struct IDEMCPBuildResult: Codable, Sendable, Equatable {
    var workspaceID: String
    var system: String
    var commandLine: String
    var succeeded: Bool
    var exitCode: Int?
    var timedOut: Bool
    var cancelled: Bool
    var summary: String
}
