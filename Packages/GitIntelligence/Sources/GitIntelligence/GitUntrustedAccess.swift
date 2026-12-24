import Foundation

/// How to run a command in a repository nobody has trusted without starting a program that the
/// repository's own files name.
///
/// Git starts such programs even for a plain read: `status` and `diff` run a file's clean filter to
/// compare it with the index and the `post-index-change` hook when they refresh the index, `log` and
/// `show` run `gpg.program` when the repository turns signatures on, and reading an object that a
/// partial clone lacks fetches it with the remote's `uploadpack`. `status` also does all of this
/// inside every submodule, with the submodule's own config. ``inspect(_:runner:environment:)`` asks
/// git what the config says, so included files and `config.worktree` count, and builds what switches
/// those programs off.
public struct GitUntrustedAccess: Sendable {
    /// Variables to add to the command's environment. The settings travel in them (`GIT_CONFIG_COUNT`)
    /// and not as `-c` arguments: git hands them on to submodules the same way, a name that holds a
    /// "=" works, and the Git console shows the command as the user knows it.
    public let environment: [String: String]
    private let watched: [URL: FileStamp]
    private let canBeReused: Bool

    /// Whether the files this was built from are unchanged. Always false when a config includes
    /// another file, because a change to that one would not be seen.
    public var isCurrent: Bool {
        canBeReused && watched.allSatisfy { FileStamp(of: $0.key) == $0.value }
    }

    /// `config` and `rev-parse` only read settings and names. Run as they are, they also report the
    /// repository's real hooks folder and config, which is what the user is asked to trust.
    public static func needsNoProtection(_ arguments: [String]) -> Bool {
        let command = arguments.first { $0 != "--no-optional-locks" }
        return command == "config" || command == "rev-parse"
    }

    /// Reads what the repository around `directory` would run. Throws when git cannot say, or when a
    /// filter cannot be switched off: the caller must then not run its command.
    /// - Parameter environment: the command's own variables, which can name another index.
    public static func inspect(
        _ directory: URL, runner: any GitRunning, environment: [String: String]? = nil
    ) async throws -> Self {
        let found = try await GitConfiguredPrograms.scan(directory, runner: runner, environment: environment)
        var overrides = [("core.hooksPath", "/dev/null")]
        var seen = Set<[UInt8]>()
        func set(_ key: [UInt8], to value: String) throws {
            guard seen.insert(key).inserted else {
                return
            }
            guard let name = String(bytes: key, encoding: .utf8) else {
                throw GitError.invalidRequest(
                    """
                        This repository was not read: its settings name a program \
                        (\(lossyText(key))) that Umbra cannot switch off.
                        """)
            }
            overrides.append((name, value))
        }
        for entry in found.repositories.flatMap(\.settings) {
            switch entry.section {
            case "filter":
                guard let subsection = entry.subsection else { continue }
                let prefix = Array("filter.".utf8) + subsection + [GitConfigSetting.dot]
                for name in ["clean", "smudge", "process"] { try set(prefix + Array(name.utf8), to: "") }
                try set(prefix + Array("required".utf8), to: "false")
            case "gpg" where entry.name == "program" || entry.name == "defaultkeycommand":
                try set(entry.key, to: "")
            case "hook":
                guard let subsection = entry.subsection else { continue }
                try set(Array("hook.".utf8) + subsection + Array(".enabled".utf8), to: "false")
            default:
                continue
            }
        }
        // Objects a partial clone lacks are fetched on demand, through programs a setting cannot replace
        // (git keeps the first `uploadpack`). A repository that names none may still fetch them.
        let namesPrograms = found.repositories.contains { $0.settings.contains(where: \.namesAProgram) }
        var variables = namesPrograms ? ["GIT_ALLOW_PROTOCOL": "none", "GIT_NO_LAZY_FETCH": "1"] : [:]
        // After the settings Umbra itself was started with, if any.
        let inherited = (environment?["GIT_CONFIG_COUNT"] ?? ProcessInfo.processInfo.environment["GIT_CONFIG_COUNT"]).flatMap { Int($0) } ?? 0
        for (position, override) in overrides.enumerated() {
            variables["GIT_CONFIG_KEY_\(inherited + position)"] = override.0
            variables["GIT_CONFIG_VALUE_\(inherited + position)"] = override.1
        }
        variables["GIT_CONFIG_COUNT"] = String(inherited + overrides.count)
        return Self(environment: variables, watched: found.watched, canBeReused: found.canBeReused)
    }
}

/// One `key` / `value` of `git config --list`. The key is kept as bytes: a filter's name may hold any
/// byte but a line break, and `String` would merge names that differ only in how a letter is composed.
struct GitConfigSetting: Sendable {
    static let dot = UInt8(ascii: ".")

    let key: [UInt8]
    let value: String

    /// The parts of `section.subsection.name`. Git prints section and name in lower case; the
    /// subsection may hold dots, or be empty, and is nil when there is none.
    var section: String { lossyText(key.prefix { $0 != Self.dot }).lowercased() }
    var name: String { lossyText(key.suffix(from: (key.lastIndex(of: Self.dot) ?? -1) + 1)).lowercased() }
    var subsection: [UInt8]? {
        guard let first = key.firstIndex(of: Self.dot), let last = key.lastIndex(of: Self.dot), first < last else {
            return nil
        }
        return Array(key[(first + 1)..<last])
    }
    var displayName: String { lossyText(key) }

    var namesAProgram: Bool {
        switch (section, subsection != nil, name) {
        case ("filter", true, "clean"), ("filter", true, "smudge"), ("filter", true, "process"),
             ("diff", true, "textconv"), ("diff", true, "command"), ("diff", false, "external"),
             ("merge", true, "driver"), ("mergetool", true, "cmd"), ("difftool", true, "cmd"),
             ("credential", _, "helper"), ("gpg", _, "program"), ("gpg", true, "defaultkeycommand"),
             ("hook", true, "command"), ("sequence", false, "editor"), ("uploadpack", false, "packobjectshook"),
             ("remote", true, "receivepack"), ("remote", true, "uploadpack"), ("remote", true, "vcs"), ("remote", true, "proxy"),
             ("core", false, "fsmonitor"), ("core", false, "sshcommand"), ("core", false, "hookspath"),
             ("core", false, "editor"), ("core", false, "pager"), ("core", false, "askpass"),
             ("core", false, "gitproxy"), ("core", false, "alternaterefscommand"):
            return true
        case ("alias", _, _), ("submodule", true, "update"):
            return value.hasPrefix("!")
        case ("protocol", false, "allow"):
            return value.lowercased() != "never"
        case ("protocol", true, "allow"):
            // An `ext::` address is itself a command line; git refuses it unless this allows it.
            return subsection.map { $0 == Array("ext".utf8) } == true && value.lowercased() != "never"
        default:
            return false
        }
    }
}

/// The settings a repository and the submodules checked out in it carry in their own files, not the
/// user's or the system's.
struct GitConfiguredPrograms: Sendable {
    struct Repository: Sendable {
        let directory: URL
        /// From the repository checked for, empty for that one itself.
        let path: String
        let settings: [GitConfigSetting]
    }

    private(set) var repositories: [Repository] = []
    private(set) var watched: [URL: FileStamp] = [:]
    private(set) var canBeReused = true

    static func scan(_ directory: URL, runner: any GitRunning, environment: [String: String]? = nil) async throws -> Self {
        var result = Self()
        var pending: [(directory: URL, path: String)] = [(directory, "")]
        var visited = Set<String>()
        while let next = pending.popLast() {
            guard visited.insert(next.directory.resolvingSymlinksInPath().path).inserted else { continue }
            pending += try await result.add(
                next.directory, path: next.path, runner: runner, environment: next.path.isEmpty ? environment : nil)
        }
        return result
    }

    /// Reads one repository and returns the submodules checked out in it.
    private mutating func add(
        _ directory: URL, path: String, runner: any GitRunning, environment: [String: String]?
    ) async throws -> [(directory: URL, path: String)] {
        let git: @Sendable ([String]) async throws -> GitOutput = { arguments in
            try await runner.run(["--no-optional-locks"] + arguments, in: directory, stdin: nil, environment: environment)
        }
        let places: [String]
        do {
            let text = try await git(["rev-parse", "--absolute-git-dir", "--git-common-dir", "--show-toplevel"]).text
            places = text.dropLast(text.hasSuffix("\n") ? 1 : 0).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        } catch let error as GitError where GitRepository.isNotARepository(error) {
            // No work tree to compare, but what config there is still counts for `log` and the like.
            canBeReused = false
            repositories.append(Repository(directory: directory, path: path, settings: try await Self.settings(git)))
            return []
        }
        guard places.count == 3 else {
            throw GitError.invalidRequest("This repository was not read: the name of its folder holds a line break.")
        }
        let gitDirectory = URL(fileURLWithPath: places[0], isDirectory: true)
        let common = URL(fileURLWithPath: places[1], relativeTo: directory.appendingPathComponent("", isDirectory: true)).standardizedFileURL
        let top = URL(fileURLWithPath: places[2], isDirectory: true)

        // Stamped before they are read, so a change in between is seen the next time.
        let configs = [common.appendingPathComponent("config"), gitDirectory.appendingPathComponent("config.worktree")]
        let index = environment?["GIT_INDEX_FILE"].map { URL(fileURLWithPath: $0, relativeTo: directory).standardizedFileURL }
            ?? gitDirectory.appendingPathComponent("index")
        for file in configs + [index] { watched[file] = FileStamp(of: file) }
        for file in configs where Self.includesAnotherFile(file) { canBeReused = false }

        async let settings = Self.settings(git)
        // From the top, because `ls-files` lists the current folder and `status` covers the whole tree.
        async let staged = runner.run(["--no-optional-locks", "ls-files", "--stage", "-z"], in: top, stdin: nil, environment: environment)
        repositories.append(Repository(directory: directory, path: path, settings: try await settings))

        var submodules: [(directory: URL, path: String)] = []
        for record in try await staged.stdout.split(separator: 0) where record.starts(with: Array("160000 ".utf8)) {
            guard let tab = record.firstIndex(of: UInt8(ascii: "\t")),
                  let name = String(bytes: record[record.index(after: tab)...], encoding: .utf8) else {
                throw GitError.invalidRequest("This repository was not read: the name of a submodule is not valid text.")
            }
            let submodule = top.appendingPathComponent(name, isDirectory: true)
            let link = submodule.appendingPathComponent(".git")
            watched[link] = FileStamp(of: link)
            // Without this git would answer for the repository around it.
            guard FileManager.default.fileExists(atPath: link.path) else { continue }
            submodules.append((submodule, path.isEmpty ? name : path + "/" + name))
        }
        return submodules
    }

    private static func settings(_ git: @Sendable ([String]) async throws -> GitOutput) async throws -> [GitConfigSetting] {
        // Not `--local`: that leaves out included files and `config.worktree`.
        let fields = try await git(["config", "--show-scope", "-z", "--list"]).stdout.split(separator: 0, omittingEmptySubsequences: false)
        return stride(from: 0, to: fields.count - 1, by: 2).compactMap { position in
            guard ["local", "worktree"].contains(lossyText(fields[position])) else {
                return nil
            }
            let parts = fields[position + 1].split(separator: UInt8(ascii: "\n"), maxSplits: 1, omittingEmptySubsequences: false)
            guard let key = parts.first else {
                return nil
            }
            return GitConfigSetting(key: Array(key), value: parts.count > 1 ? lossyText(parts[1]) : "")
        }
    }

    private static func includesAnotherFile(_ config: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: config.path) else {
            return false
        }
        guard let data = try? Data(contentsOf: config) else {
            return true
        }
        return lossyText(data).lowercased().contains("[include")
    }
}

/// Tells whether a file is the one seen before. A missing file has a stamp too, so its creation counts.
struct FileStamp: Sendable, Equatable {
    private let modified: Date?
    private let size: UInt64?
    private let number: UInt64?

    init(of file: URL) {
        let attributes = try? FileManager.default.attributesOfItem(atPath: file.resolvingSymlinksInPath().path)
        modified = attributes?[.modificationDate] as? Date
        size = (attributes?[.size] as? NSNumber)?.uint64Value
        number = (attributes?[.systemFileNumber] as? NSNumber)?.uint64Value
    }
}

/// Config bytes as text. Bytes that are not UTF-8 are replaced, not refused: a setting that cannot
/// be read as text still has to be recognized by the parts that can.
private func lossyText(_ bytes: some Collection<UInt8>) -> String {
    // swiftlint:disable:next optional_data_string_conversion
    String(decoding: bytes, as: UTF8.self)
}
