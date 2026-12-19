import Foundation

/// `git status --porcelain=v1 -z`.
public enum GitStatusParser {
    public static func parse(_ porcelain: String) -> [GitStatusEntry] { parse(Data(porcelain.utf8)) }

    /// Reads the records as bytes: two status letters, a space, then the path. Slicing by
    /// `Character` would fold a path's leading combining mark into the space before it.
    public static func parse(_ data: Data) -> [GitStatusEntry] {
        let records = data.split(separator: 0, omittingEmptySubsequences: true)
        var entries: [GitStatusEntry] = []
        var index = 0
        while index < records.count {
            let record = records[index]
            index += 1
            guard record.count > 3 else { continue }
            let bytes = Array(record)
            let indexCode = Character(UnicodeScalar(bytes[0])), worktreeCode = Character(UnicodeScalar(bytes[1]))
            let path = String(decoding: bytes[3...], as: UTF8.self)
            var original: String?
            if indexCode == "R" || indexCode == "C" || worktreeCode == "R" || worktreeCode == "C" {
                if index < records.count { original = String(decoding: records[index], as: UTF8.self) }
                index += 1
            }
            entries.append(GitStatusEntry(path: path, originalPath: original, indexCode: indexCode, worktreeCode: worktreeCode))
        }
        return entries
    }
}

/// `%D` decorations, e.g. `HEAD -> main, origin/main, tag: v1`.
public enum GitRefParser {
    public static func parse(_ decoration: String, remotes: Set<String> = ["origin", "upstream"]) -> [GitRef] {
        var refs: [GitRef] = []
        for part in decoration.split(separator: ",") {
            var item = part.trimmingCharacters(in: .whitespaces)
            guard !item.isEmpty else { continue }
            if item.hasPrefix("HEAD -> ") {
                refs.append(GitRef(name: "HEAD", kind: .head))
                item = String(item.dropFirst("HEAD -> ".count))
                refs.append(GitRef(name: item, kind: .localBranch))
            } else if item == "HEAD" {
                refs.append(GitRef(name: "HEAD", kind: .head))
            } else if item.hasPrefix("tag: ") {
                refs.append(GitRef(name: String(item.dropFirst(5)), kind: .tag))
            } else if let slash = item.firstIndex(of: "/"), remotes.contains(String(item[..<slash])) {
                refs.append(GitRef(name: item, kind: .remoteBranch))
            } else {
                refs.append(GitRef(name: item, kind: .localBranch))
            }
        }
        return refs
    }
}

/// Output of `git log --format=<GitLogParser.format>`.
public enum GitLogParser {
    public static let format = "%H%x00%P%x00%an%x00%ae%x00%at%x00%D%x00%s%x1e"

    public static func parse(_ output: String, remotes: Set<String> = ["origin", "upstream"]) -> [GitCommit] {
        var commits: [GitCommit] = []
        for record in output.split(separator: "\u{1e}", omittingEmptySubsequences: true) {
            let fields = record.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 7 else { continue }
            let hash = fields[0].trimmingCharacters(in: .whitespacesAndNewlines)
            guard hash.count >= 7 else { continue }
            commits.append(GitCommit(
                hash: hash,
                parents: fields[1].split(separator: " ").map(String.init),
                author: fields[2],
                email: fields[3],
                date: Date(timeIntervalSince1970: TimeInterval(fields[4]) ?? 0),
                refs: GitRefParser.parse(fields[5], remotes: remotes),
                subject: fields[6]
            ))
        }
        return commits
    }
}

/// `git diff-tree -r -M --name-status -z`.
public enum GitNameStatusParser {
    public static func parse(_ output: String) -> [GitChangedFile] {
        let tokens = output.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)
        var files: [GitChangedFile] = []
        var index = 0
        while index < tokens.count {
            let code = tokens[index]
            index += 1
            guard let letter = code.first else { continue }
            if letter == "R" || letter == "C" {
                guard index + 1 < tokens.count else { break }
                files.append(GitChangedFile(status: letter, path: tokens[index + 1], oldPath: tokens[index]))
                index += 2
            } else {
                guard index < tokens.count else { break }
                files.append(GitChangedFile(status: letter, path: tokens[index], oldPath: nil))
                index += 1
            }
        }
        return files
    }
}

/// `git diff-tree -r -M --numstat -z`: `added<TAB>removed<TAB>path<NUL>`, and for a rename
/// `added<TAB>removed<TAB><NUL>old<NUL>new<NUL>`. Binary files report `-` for both counts.
/// The result is keyed by the new path.
public enum GitNumstatParser {
    public static func parse(_ output: String) -> [String: (additions: Int?, deletions: Int?)] {
        let tokens = output.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
        var result: [String: (additions: Int?, deletions: Int?)] = [:]
        var index = 0
        while index < tokens.count {
            let parts = tokens[index].split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            index += 1
            guard parts.count == 3 else { continue }
            let additions = Int(parts[0])
            let deletions = Int(parts[1])
            if parts[2].isEmpty {
                guard index + 1 < tokens.count else { break }
                result[tokens[index + 1]] = (additions, deletions)
                index += 2
            } else {
                result[String(parts[2])] = (additions, deletions)
            }
        }
        return result
    }
}

/// `git blame --porcelain`. Commit details appear only the first time a commit is seen, so they
/// are cached by hash; `filename` and the original line belong to each line group and are read
/// per group. The result is indexed by final line (0-based).
public enum GitBlameParser {
    public static func parse(_ output: String) -> [GitBlameLine] {
        struct Info {
            var author = ""
            var email = ""
            var time: TimeInterval = 0
            var committer = ""
            var committerTime: TimeInterval?
            var summary = ""
            var previous: GitBlamePrevious?
            var boundary = false
        }
        var cache: [String: Info] = [:]
        var lines: [GitBlameLine] = []
        var currentHash: String?
        var currentFinalLine = 0
        var currentOriginalLine = 0
        var currentPath = ""
        var pending = Info()

        for raw in output.split(separator: "\n", omittingEmptySubsequences: false) {
            if raw.hasPrefix("\t") {
                guard let hash = currentHash else { continue }
                if cache[hash] == nil { cache[hash] = pending }
                let info = cache[hash] ?? pending
                let date = Date(timeIntervalSince1970: info.time)
                let isUncommitted = hash.allSatisfy { $0 == "0" }
                let entry = GitBlameLine(
                    hash: hash,
                    author: info.author,
                    date: date,
                    summary: info.summary,
                    isUncommitted: isUncommitted,
                    authorEmail: info.email,
                    committer: info.committer,
                    committerDate: info.committerTime.map { Date(timeIntervalSince1970: $0) } ?? date,
                    originalLine: currentOriginalLine,
                    originalPath: currentPath,
                    // git points an uncommitted line's `previous` at HEAD; there is no commit to step back from.
                    previous: isUncommitted ? nil : info.previous,
                    isBoundary: info.boundary
                )
                while lines.count < currentFinalLine - 1 { lines.append(entry) }
                if lines.count == currentFinalLine - 1 { lines.append(entry) }
                currentHash = nil
                continue
            }
            if currentHash == nil {
                let parts = raw.split(separator: " ")
                if parts.count >= 3, parts[0].count >= 40, parts[0].allSatisfy(\.isHexDigit),
                   let original = Int(parts[1]), let final = Int(parts[2]) {
                    currentHash = String(parts[0])
                    currentFinalLine = final
                    currentOriginalLine = original
                    pending = cache[String(parts[0])] ?? Info()
                }
                continue
            }
            if raw.hasPrefix("author ") {
                pending.author = String(raw.dropFirst(7))
            } else if raw.hasPrefix("author-mail ") {
                pending.email = String(raw.dropFirst(12)).trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
            } else if raw.hasPrefix("author-time ") {
                pending.time = TimeInterval(raw.dropFirst(12)) ?? 0
            } else if raw.hasPrefix("committer ") {
                pending.committer = String(raw.dropFirst(10))
            } else if raw.hasPrefix("committer-time ") {
                pending.committerTime = TimeInterval(raw.dropFirst(15))
            } else if raw.hasPrefix("summary ") {
                pending.summary = String(raw.dropFirst(8))
            } else if raw.hasPrefix("previous ") {
                // `previous <hash> <path>`; the path may hold spaces.
                let rest = raw.dropFirst(9)
                if let space = rest.firstIndex(of: " ") {
                    pending.previous = GitBlamePrevious(
                        hash: String(rest[..<space]), path: String(rest[rest.index(after: space)...]))
                }
            } else if raw == "boundary" {
                pending.boundary = true
            } else if raw.hasPrefix("filename ") {
                currentPath = String(raw.dropFirst(9))
            }
        }
        return lines
    }
}
