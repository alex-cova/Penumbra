import DatabaseKit
import Foundation
import Observation

/// The data sources saved on this Mac. Passwords are not in the file.
@MainActor
@Observable
final class IDEDatabaseCatalog {
    private(set) var connections: [DatabaseConnection] = []
    let storeURL: URL
    let history: IDEDatabaseQueryHistory
    @ObservationIgnored private var file: IDEStoreFile<File>

    init(storeURL: URL, report: @escaping IDEStoreFileReport.Handler = IDEStoreFileReport.postNotification) {
        self.storeURL = storeURL
        file = IDEStoreFile(
            url: storeURL, title: "Data Sources", formatting: [.prettyPrinted, .sortedKeys], report: report)
        history = IDEDatabaseQueryHistory(url: storeURL.deletingLastPathComponent().appendingPathComponent("database-query-history.json"))
        if case .contents(let stored) = file.load() {
            connections = stored.connections.sorted { $0.sortIndex < $1.sortIndex }
        }
    }

    static var defaultStoreURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("com.umbra.editor", isDirectory: true)
            .appendingPathComponent("database-connections.json")
    }

    func connection(id: UUID) -> DatabaseConnection? {
        connections.first { $0.id == id }
    }

    func upsert(_ connection: DatabaseConnection) {
        var stored = connection
        if let index = connections.firstIndex(where: { $0.id == connection.id }) {
            stored.sortIndex = connections[index].sortIndex
            stored.lastStatement = connection.lastStatement.isEmpty
                ? connections[index].lastStatement
                : connection.lastStatement
            connections[index] = stored
        } else {
            stored.sortIndex = (connections.map(\.sortIndex).max() ?? -1) + 1
            connections.append(stored)
        }
        connections.sort { $0.sortIndex < $1.sortIndex }
        persist()
    }

    func updateLastStatement(id: UUID, _ statement: String) {
        guard let index = connections.firstIndex(where: { $0.id == id }) else { return }
        connections[index].lastStatement = statement
        persist()
    }

    func remove(id: UUID) {
        connections.removeAll { $0.id == id }
        persist()
        Task { await history.remove(source: id) }
    }

    private func persist() {
        file.save(File(connections: connections))
    }

    private struct File: Codable {
        var connections: [DatabaseConnection]
    }
}
