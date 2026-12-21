import Foundation

/// One loaded `http-client.env.json` / `http-client.private.env.json` pair.
struct HTTPEnvironmentSnapshot: Equatable, Sendable {
    var names: [String]
    var valuesByName: [String: [String: String]]
    /// Keys whose value came from the private file. Completion must not preview those.
    var privateKeysByName: [String: Set<String>]

    static let empty = HTTPEnvironmentSnapshot(names: [], valuesByName: [:], privateKeysByName: [:])

    func values(for name: String?) -> [String: String] {
        guard let name, let values = valuesByName[name] else { return [:] }
        return values
    }

    func privateKeys(for name: String?) -> Set<String> {
        guard let name else { return [] }
        return privateKeysByName[name] ?? []
    }
}

/// IntelliJ-style HTTP environments for one window. The selected name is remembered here;
/// the files are re-read from the `.http` folder, then the project root.
final class HTTPEnvironmentStore: @unchecked Sendable {
    private let lock = NSLock()
    private var snapshot = HTTPEnvironmentSnapshot.empty
    private var selectedName: String?
    private var projectRoot: URL?

    var names: [String] {
        lock.lock()
        defer { lock.unlock() }
        return snapshot.names
    }

    var resolvedName: String? {
        lock.lock()
        defer { lock.unlock() }
        return resolvedNameLocked()
    }

    var selectedValues: [String: String] {
        lock.lock()
        defer { lock.unlock() }
        return snapshot.values(for: resolvedNameLocked())
    }

    func setProjectRoot(_ url: URL?) {
        lock.lock()
        projectRoot = url
        lock.unlock()
    }

    func select(_ name: String?) {
        lock.lock()
        selectedName = name
        lock.unlock()
    }

    func reload(fileURL: URL?) {
        lock.lock()
        let root = projectRoot
        lock.unlock()
        let loaded = HTTPEnvironmentFiles.load(fileURL: fileURL, projectRoot: root)
        lock.lock()
        snapshot = loaded
        if let selectedName, !loaded.names.contains(selectedName) {
            self.selectedName = loaded.names.first
        } else if selectedName == nil {
            selectedName = loaded.names.first
        }
        lock.unlock()
    }

    /// Public values are previewed; private values are named without their secret.
    func completionItems(fileURL: URL?) -> [(name: String, detail: String)] {
        lock.lock()
        let root = projectRoot
        let selected = selectedName
        lock.unlock()
        let loaded = HTTPEnvironmentFiles.load(fileURL: fileURL, projectRoot: root)
        let name: String? = {
            if let selected, loaded.names.contains(selected) { return selected }
            return loaded.names.first
        }()
        let values = loaded.values(for: name)
        let privateKeys = loaded.privateKeys(for: name)
        return values.keys.sorted().map { key in
            (key, privateKeys.contains(key) ? "private" : values[key] ?? "")
        }
    }

    private func resolvedNameLocked() -> String? {
        if let selectedName, snapshot.names.contains(selectedName) {
            return selectedName
        }
        return snapshot.names.first
    }
}

enum HTTPEnvironmentFiles {
    static let publicFileName = "http-client.env.json"
    static let privateFileName = "http-client.private.env.json"
    static let sharedName = "$shared"

    /// The `.http` file's folder when it has an env file, otherwise the project root.
    static func directory(fileURL: URL?, projectRoot: URL?) -> URL? {
        if let folder = fileURL?.deletingLastPathComponent(), hasEnvironmentFile(in: folder) {
            return folder
        }
        if let projectRoot, hasEnvironmentFile(in: projectRoot) {
            return projectRoot
        }
        return nil
    }

    static func load(fileURL: URL?, projectRoot: URL?) -> HTTPEnvironmentSnapshot {
        guard let directory = directory(fileURL: fileURL, projectRoot: projectRoot) else {
            return .empty
        }
        let publicEnvironments = read(directory.appendingPathComponent(publicFileName))
        let privateEnvironments = read(directory.appendingPathComponent(privateFileName))
        return merge(publicEnvironments: publicEnvironments, privateEnvironments: privateEnvironments)
    }

    static func merge(
        publicEnvironments: [String: [String: String]],
        privateEnvironments: [String: [String: String]]
    ) -> HTTPEnvironmentSnapshot {
        var combined = publicEnvironments
        var privateKeys: [String: Set<String>] = [:]
        for (name, values) in privateEnvironments {
            var merged = combined[name] ?? [:]
            for (key, value) in values {
                merged[key] = value
                privateKeys[name, default: []].insert(key)
            }
            combined[name] = merged
        }

        let sharedPublic = combined[sharedName] ?? [:]
        let sharedPrivate = privateKeys[sharedName] ?? []
        var valuesByName: [String: [String: String]] = [:]
        var privateKeysByName: [String: Set<String>] = [:]
        for (name, values) in combined where name != sharedName {
            var merged = sharedPublic
            for (key, value) in values {
                merged[key] = value
            }
            valuesByName[name] = merged
            var keys = sharedPrivate
            keys.formUnion(privateKeys[name] ?? [])
            privateKeysByName[name] = keys
        }
        let names = valuesByName.keys.sorted()
        return HTTPEnvironmentSnapshot(
            names: names,
            valuesByName: valuesByName,
            privateKeysByName: privateKeysByName
        )
    }

    private static func hasEnvironmentFile(in directory: URL) -> Bool {
        let manager = FileManager.default
        return manager.fileExists(atPath: directory.appendingPathComponent(publicFileName).path)
            || manager.fileExists(atPath: directory.appendingPathComponent(privateFileName).path)
    }

    private static func read(_ url: URL) -> [String: [String: String]] {
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        var environments: [String: [String: String]] = [:]
        for (name, raw) in object {
            guard let fields = raw as? [String: Any] else { continue }
            var values: [String: String] = [:]
            for (key, value) in fields {
                if let text = stringify(value) {
                    values[key] = text
                }
            }
            environments[name] = values
        }
        return environments
    }

    private static func stringify(_ value: Any) -> String? {
        if value is NSNull { return nil }
        if let text = value as? String { return text }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return number.boolValue ? "true" : "false"
            }
            return number.stringValue
        }
        return nil
    }
}
