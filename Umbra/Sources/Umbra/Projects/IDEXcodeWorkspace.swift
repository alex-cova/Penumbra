import Foundation

/// The `.xcworkspace` of a folder: which projects it holds. Read without running anything.
enum IDEXcodeWorkspace {
    /// The workspace directly inside `root`: the one named like the folder or a project beside it,
    /// else the first by name. The `project.xcworkspace` inside a project is not listed here.
    static func find(in root: URL, fileManager: FileManager = .default) -> URL? {
        let entries = (try? fileManager.contentsOfDirectory(atPath: root.path)) ?? []
        let workspaces = entries
            .filter { $0.hasSuffix(".xcworkspace") && !$0.hasPrefix(".") }
            .filter { fileManager.fileExists(atPath: root.appendingPathComponent($0 + "/contents.xcworkspacedata").path) }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        let preferred = [root.lastPathComponent] + entries.filter { $0.hasSuffix(".xcodeproj") }
            .map { ($0 as NSString).deletingPathExtension }.sorted()
        let name = preferred.lazy.map { $0 + ".xcworkspace" }.first(where: workspaces.contains) ?? workspaces.first
        return name.map { root.appendingPathComponent($0, isDirectory: true) }
    }

    static func definitionFile(_ workspace: URL) -> URL {
        workspace.appendingPathComponent("contents.xcworkspacedata")
    }

    /// The `.xcodeproj`s the workspace refers to that exist, in its order.
    static func projects(in workspace: URL, fileManager: FileManager = .default) -> [URL] {
        guard let data = try? Data(contentsOf: definitionFile(workspace)) else { return [] }
        let base = workspace.deletingLastPathComponent()
        var seen = Set<String>()
        return references(in: data, base: base)
            .filter { $0.pathExtension == "xcodeproj" && seen.insert($0.path).inserted }
            .filter { fileManager.fileExists(atPath: $0.path) }
    }

    /// Every file reference, resolved: `group:` is inside the enclosing group, `container:` inside
    /// the workspace's folder, `absolute:` as written.
    static func references(in data: Data, base: URL) -> [URL] {
        let reader = Reader(base: base)
        let parser = XMLParser(data: data)
        parser.delegate = reader
        parser.parse()
        return reader.files
    }

    private final class Reader: NSObject, XMLParserDelegate {
        let base: URL
        var groups: [URL] = []
        var files: [URL] = []

        init(base: URL) { self.base = base }

        private func resolve(_ location: String?) -> URL? {
            guard let location, let colon = location.firstIndex(of: ":") else { return nil }
            let path = String(location[location.index(after: colon)...])
            let parent: URL
            switch location[..<colon] {
            case "group": parent = groups.last ?? base
            case "container", "self": parent = base
            case "absolute": return URL(fileURLWithPath: path).standardizedFileURL
            default: return nil
            }
            return path.isEmpty ? parent : parent.appendingPathComponent(path).standardizedFileURL
        }

        func parser(
            _ parser: XMLParser, didStartElement element: String, namespaceURI: String?,
            qualifiedName: String?, attributes: [String: String] = [:]
        ) {
            switch element {
            case "Group": groups.append(resolve(attributes["location"]) ?? groups.last ?? base)
            case "FileRef": resolve(attributes["location"]).map { files.append($0) }
            default: break
            }
        }

        func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName: String?) {
            if element == "Group" { _ = groups.popLast() }
        }
    }
}

/// What a scheme file says it builds, runs and tests, by target name.
struct IDEXcodeScheme: Equatable, Sendable {
    var name: String
    var builds: Set<String> = []
    var runs: String?
    var tests: Set<String> = []

    /// The schemes saved in `containers` (projects and workspaces): the shared ones, then this
    /// user's. Schemes Xcode makes on its own have no file and are not listed.
    static func load(containers: [URL], user: String = NSUserName(), fileManager: FileManager = .default) -> [IDEXcodeScheme] {
        var schemes: [IDEXcodeScheme] = []
        for container in containers {
            for folder in ["xcshareddata/xcschemes", "xcuserdata/\(user).xcuserdatad/xcschemes"] {
                let directory = container.appendingPathComponent(folder, isDirectory: true)
                let files = (try? fileManager.contentsOfDirectory(atPath: directory.path)) ?? []
                for file in files.sorted() where file.hasSuffix(".xcscheme") {
                    let name = (file as NSString).deletingPathExtension
                    guard !schemes.contains(where: { $0.name == name }),
                          let data = try? Data(contentsOf: directory.appendingPathComponent(file)) else { continue }
                    schemes.append(parse(data, name: name))
                }
            }
        }
        return schemes
    }

    static func parse(_ data: Data, name: String) -> IDEXcodeScheme {
        let reader = Reader(scheme: IDEXcodeScheme(name: name))
        let parser = XMLParser(data: data)
        parser.delegate = reader
        parser.parse()
        return reader.scheme
    }

    private final class Reader: NSObject, XMLParserDelegate {
        var scheme: IDEXcodeScheme
        var path: [String] = []
        var skippedTest = false

        init(scheme: IDEXcodeScheme) { self.scheme = scheme }

        func parser(
            _ parser: XMLParser, didStartElement element: String, namespaceURI: String?,
            qualifiedName: String?, attributes: [String: String] = [:]
        ) {
            path.append(element)
            if element == "TestableReference" { skippedTest = attributes["skipped"] == "YES" }
            guard element == "BuildableReference", let target = attributes["BlueprintName"] else { return }
            if path.contains("BuildActionEntry") {
                scheme.builds.insert(target)
            } else if path.contains("TestableReference") {
                if !skippedTest { scheme.tests.insert(target) }
            } else if path.contains("LaunchAction"), path.contains("BuildableProductRunnable") {
                scheme.runs = target
            }
        }

        func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName: String?) {
            _ = path.popLast()
        }
    }

    // MARK: Choosing

    /// The scheme that builds and runs `target`. `picked` wins unless its file says it does neither.
    /// `listed` are the schemes `xcodebuild` knows, which include ones with no file.
    static func forProgram(_ target: String, picked: String?, listed: [String], files: [IDEXcodeScheme]) -> String? {
        if let picked, listed.contains(picked),
           files.first(where: { $0.name == picked }).map({ $0.runs == target || $0.builds.contains(target) }) ?? true {
            return picked
        }
        let known = files.filter { listed.contains($0.name) }
        let running = known.filter { $0.runs == target }.map(\.name)
        return running.first { $0 == target } ?? running.first
            ?? listed.first { $0 == target }
            ?? known.first { $0.builds.contains(target) }?.name
            ?? listed.first
    }

    /// The scheme that tests `target`. `picked` wins unless its file says it does not.
    static func forTests(of targets: Set<String>, picked: String?, listed: [String], files: [IDEXcodeScheme]) -> String? {
        if let picked, listed.contains(picked),
           files.first(where: { $0.name == picked }).map({ !$0.tests.isDisjoint(with: targets) }) ?? true {
            return picked
        }
        return files.first { listed.contains($0.name) && !$0.tests.isDisjoint(with: targets) }?.name
            ?? listed.first { targets.contains($0) }
            ?? listed.first
    }
}
