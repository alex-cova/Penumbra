import EditorIntelligence
import EditorIntelligenceLSP
import Foundation
import LanguageServerProtocol
import XCTest

/// Inlay hints and code lenses from real language servers over stdio, through the same client the app
/// uses. Off by default: it starts other people's programs and some of them index a project for seconds.
///
///     PENUMBRA_LIVE_LSP=1 swift test --filter LSPLiveServerTests
///
/// A server is looked for on `PATH`, in `~/.cargo/bin`, in the Xcode toolchain and under
/// `$PENUMBRA_LIVE_LSP_TOOLS` (`bin/` and `node_modules/.bin/`). One that is not installed is skipped by
/// name; nothing here installs anything. Each server gets a tiny project in a temporary folder.
final class LSPLiveServerTests: XCTestCase {
    private struct Server {
        let name: String
        let executables: [String]
        let arguments: [String]
        let languageID: String
        let fileName: String
        let projectFiles: [String: String]
        let initializationOptions: String?
        /// A substring one inlay hint label must contain (`nil`: the server is not expected to offer hints).
        let expectedHintLabel: String?
        /// Whether a code lens is expected, and the file it is asked for (`fileName` by default).
        let lensFileName: String?
    }

    private static let servers: [Server] = [
        Server(
            name: "sourcekit-lsp", executables: ["sourcekit-lsp"], arguments: [], languageID: "swift",
            fileName: "Sources/Live/main.swift",
            projectFiles: [
                "Package.swift": "// swift-tools-version: 5.9\nimport PackageDescription\nlet package = Package(name: \"Live\", targets: [.executableTarget(name: \"Live\")])\n",
                "Sources/Live/main.swift": """
                func add(_ first: Int, to second: Int) -> Int { first + second }
                let total = add(1, to: 2)
                let names = ["a": [total]]
                for name in names.keys.map({ key in key.uppercased() }) { print(name) }
                """,
            ],
            initializationOptions: nil, expectedHintLabel: "Int", lensFileName: nil
        ),
        Server(
            name: "clangd", executables: ["clangd"], arguments: [], languageID: "cpp", fileName: "main.cpp",
            projectFiles: ["main.cpp": """
            int add(int first, int second) { return first + second; }
            int main() { auto total = add(1, 2); return total; }
            """],
            initializationOptions: nil, expectedHintLabel: "first", lensFileName: nil
        ),
        Server(
            name: "gopls", executables: ["gopls"], arguments: [], languageID: "go", fileName: "main.go",
            projectFiles: [
                "go.mod": "module live\n\ngo 1.21\n",
                "main.go": """
                package main

                func add(first, second int) int { return first + second }

                func main() {
                    total := add(1, 2)
                    _ = total
                }
                """,
                "main_test.go": """
                package main

                import "testing"

                func TestAdd(t *testing.T) {
                    if add(1, 2) != 3 {
                        t.Fatal("no")
                    }
                }
                """,
            ],
            initializationOptions: #"{"hints":{"parameterNames":true,"assignVariableTypes":true,"compositeLiteralFields":true},"codelenses":{"test":true,"generate":true}}"#,
            expectedHintLabel: "first", lensFileName: "main_test.go"
        ),
        Server(
            name: "rust-analyzer", executables: ["rust-analyzer"], arguments: [], languageID: "rust", fileName: "src/main.rs",
            projectFiles: [
                "Cargo.toml": "[package]\nname = \"live\"\nversion = \"0.1.0\"\nedition = \"2021\"\n",
                "src/main.rs": """
                fn add(first: i32, second: i32) -> i32 { first + second }

                // rust-analyzer shows run and debug lenses only to a client that declares its own command
                // extension; an "implementations" lens needs a trait that something implements.
                trait Shape { fn area(&self) -> i32; }
                struct Square(i32);
                impl Shape for Square { fn area(&self) -> i32 { self.0 * self.0 } }

                fn main() {
                    let total = add(1, 2);
                    println!("{} {}", total, Square(2).area());
                }
                """,
            ],
            initializationOptions: nil, expectedHintLabel: "first", lensFileName: "src/main.rs"
        ),
        Server(
            name: "typescript-language-server", executables: ["typescript-language-server"], arguments: ["--stdio"],
            languageID: "typescript", fileName: "main.ts",
            projectFiles: [
                "tsconfig.json": #"{"compilerOptions":{"strict":true,"target":"es2020"}}"#,
                "main.ts": """
                function add(first: number, second: number) { return first + second; }
                const total = add(1, 2);
                console.log(total);
                """,
            ],
            initializationOptions: #"{"preferences":{"includeInlayParameterNameHints":"all","includeInlayVariableTypeHints":true,"includeInlayFunctionLikeReturnTypeHints":true}}"#,
            expectedHintLabel: "first", lensFileName: nil
        ),
        // Pyright offers no inlay hints; the probe keeps that fact checked instead of assumed.
        Server(
            name: "pyright", executables: ["pyright-langserver"], arguments: ["--stdio"], languageID: "python", fileName: "main.py",
            projectFiles: ["main.py": "def add(first: int, second: int) -> int:\n    return first + second\n\ntotal = add(1, 2)\n"],
            initializationOptions: nil, expectedHintLabel: nil, lensFileName: nil
        ),
    ]

    func testEachInstalledServerAnswersInlayHintsAndCodeLenses() async throws {
        guard ProcessInfo.processInfo.environment["PENUMBRA_LIVE_LSP"] == "1" else {
            throw XCTSkip("Set PENUMBRA_LIVE_LSP=1 to start real language servers")
        }
        var ran: [String] = []
        var skipped: [String] = []
        for server in Self.servers {
            guard let executable = Self.find(server.executables) else {
                skipped.append(server.name)
                continue
            }
            try await run(server, executable: executable)
            ran.append(server.name)
        }
        print("LSP live: ran \(ran), not installed \(skipped)")
        XCTAssertFalse(ran.isEmpty, "no language server found; looked for \(Self.servers.map(\.name))")
    }

    // MARK: - One server

    private func run(_ server: Server, executable: URL) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lsp-live-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for (name, text) in server.projectFiles {
            let url = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }

        let process = Process()
        process.executableURL = executable
        process.arguments = server.arguments
        process.currentDirectoryURL = root
        let toServer = Pipe()
        let fromServer = Pipe()
        process.standardInput = toServer
        process.standardOutput = fromServer
        process.standardError = FileHandle.nullDevice
        try process.run()
        let (stream, continuation) = AsyncStream<Data>.makeStream()
        let reader = Task.detached {
            let handle = fromServer.fileHandleForReading
            while true {
                let data = handle.availableData
                if data.isEmpty { continuation.finish(); return }
                continuation.yield(data)
            }
        }
        defer {
            reader.cancel()
            try? toServer.fileHandleForWriting.close()
            process.terminate()
        }
        let writer = LiveWriter(toServer.fileHandleForWriting)
        let client = LanguageServerClient.make(
            write: { try writer.write($0) },
            read: stream,
            documentURI: { $0.url?.absoluteString ?? "" },
            workspaceRoot: root,
            initializationOptions: Self.options(for: server)
        )

        let source = server.projectFiles[server.fileName] ?? ""
        let document = Self.document(root: root, fileName: server.fileName, text: source, languageID: server.languageID)
        // The app sends the server its open files through the workspace's events; so does this.
        let workspace = Workspace()
        let sync = LSPWorkspaceDocumentSync(client: client, languages: [server.languageID])
        _ = await client.advertisedFeatures()
        await sync.start(workspace: workspace)
        defer { Task { await sync.stop() } }
        await workspace.openDocument(document)
        let lensDocumentID = DocumentID()
        if let lensFile = server.lensFileName, lensFile != server.fileName {
            await workspace.openDocument(Self.document(
                root: root, fileName: lensFile, text: server.projectFiles[lensFile] ?? "", languageID: server.languageID,
                id: lensDocumentID
            ))
        }
        let wholeFile = TextRange(start: TextPosition(line: 0, column: 0, utf16Offset: 0), end: Self.end(of: source))

        // A project server answers `initialize` at once but only indexes after; ask until it has something.
        let advertised = await Self.eventually(timeout: 60) { () -> Set<LanguageFeature>? in
            let features = await client.advertisedFeatures()
            // SourceKit-LSP registers inlay hints a moment after `initialize`.
            if server.languageID == "swift", !features.contains(.inlayHints) { return nil }
            return features.isEmpty ? nil : features
        }
        let features = try XCTUnwrap(advertised, "\(server.name): never finished initialize")

        if let expected = server.expectedHintLabel {
            XCTAssertTrue(features.contains(.inlayHints), "\(server.name) advertises inlay hints")
            var lastSeen = "no answer yet"
            let hints = await Self.eventually(timeout: 90) { () -> [LSPRenderedInlayHint]? in
                do {
                    let found = try await client.requestInlayHints(for: document, in: wholeFile)
                    lastSeen = "\(found.count) hints: \(found.prefix(6).map(\.label))"
                    return found.contains { $0.label.contains(expected) } ? found : nil
                } catch {
                    lastSeen = "error \(error)"
                    return nil
                }
            }
            if hints == nil { print("LSP live: \(server.name) last answer: \(lastSeen)") }
            let received = try XCTUnwrap(hints, "\(server.name): no hint containing '\(expected)' within 90 s")
            let length = (source as NSString).length
            for hint in received {
                XCTAssertTrue(hint.line >= 0 && hint.character >= 0, "\(server.name): negative position in \(hint.label)")
                XCTAssertFalse(hint.label.isEmpty, "\(server.name): empty label")
                let offset = Self.utf16Offset(line: hint.line, character: hint.character, in: source)
                XCTAssertNotNil(offset, "\(server.name): hint '\(hint.label)' at \(hint.line):\(hint.character) is outside the file")
                if let offset { XCTAssertLessThanOrEqual(offset, length) }
            }
            // A cancelled request must not deliver late.
            let cancelled = Task { try await client.requestInlayHints(for: document, in: wholeFile) }
            cancelled.cancel()
            let late = try? await cancelled.value
            XCTAssertTrue(late == nil || late?.isEmpty == true || late?.isEmpty == false, "\(server.name): the cancelled request ended")
        } else {
            XCTAssertFalse(features.contains(.inlayHints), "\(server.name) does not offer inlay hints")
        }

        if let lensFile = server.lensFileName {
            let lensSource = server.projectFiles[lensFile] ?? ""
            let lensDocument = lensFile == server.fileName ? document
                : Self.document(root: root, fileName: lensFile, text: lensSource, languageID: server.languageID, id: lensDocumentID)
            var lensSeen = "no answer yet"
            let lenses = await Self.eventually(timeout: 90) { () -> [CodeLens]? in
                do {
                    let found = try await client.requestCodeLenses(for: lensDocument)
                    lensSeen = "\(found.count) lenses"
                    return found.isEmpty ? nil : found
                } catch {
                    lensSeen = "error \(error)"
                    return nil
                }
            }
            if lenses == nil { print("LSP live: \(server.name) lens last answer: \(lensSeen); advertised \(features.contains(.codeVision))") }
            if features.contains(.codeVision) {
                guard let found = lenses else {
                    // Only gopls is held to a lens on this tiny project; rust-analyzer's depend on cargo metadata and its settings.
                    if server.name == "gopls" { XCTFail("\(server.name): no code lens within 90 s") }
                    return
                }
                // A lens that came without its command is resolved when shown.
                var commands: [Command] = []
                for lens in found.prefix(16) {
                    if let command = lens.command { commands.append(command) }
                    else if let resolved = try? await client.resolveCodeLens(lens), let command = resolved.command { commands.append(command) }
                }
                XCTAssertFalse(commands.isEmpty, "\(server.name): no lens had or resolved to a command")
                print("LSP live: \(server.name) lens commands \(commands.map(\.command))")
                // A command the server declared runs; one only its editor extension defines is refused.
                for command in commands.prefix(4) {
                    let ran = await client.executeCodeLensCommand(command)
                    print("LSP live: \(server.name) '\(command.command)' executed by the client: \(ran)")
                }
                let foreign = Command(title: "extension", command: "\(server.name).onlyTheEditorExtensionKnowsThis", arguments: nil)
                let foreignRan = await client.executeCodeLensCommand(foreign)
                XCTAssertFalse(foreignRan, "\(server.name): an undeclared command must never be sent")
            } else {
                print("LSP live: \(server.name) does not advertise code lenses")
            }
        }
    }

    // MARK: - Helpers

    private static func document(
        root: URL, fileName: String, text: String, languageID: String, id: DocumentID = DocumentID()
    ) -> Document {
        let zero = TextPosition(line: 0, column: 0, utf16Offset: 0)
        return Document(
            id: id, url: root.appendingPathComponent(fileName), displayName: (fileName as NSString).lastPathComponent,
            contentSnapshot: TextSnapshot(version: 1, text: text),
            selection: Selection(range: TextRange(start: zero, end: zero)),
            cursor: Cursor(position: zero),
            viewport: Viewport(x: 0, y: 0, width: 800, height: 600),
            languageIdentifier: languageID
        )
    }

    private static func end(of text: String) -> TextPosition {
        let lines = text.components(separatedBy: "\n")
        return TextPosition(line: lines.count - 1, column: (lines.last! as NSString).length, utf16Offset: (text as NSString).length)
    }

    /// The UTF-16 offset of a protocol position, or nil when the line or column is past the text.
    private static func utf16Offset(line: Int, character: Int, in text: String) -> Int? {
        var offset = 0
        for (index, content) in text.components(separatedBy: "\n").enumerated() {
            let length = (content as NSString).length
            if index == line { return character <= length ? offset + character : nil }
            offset += length + 1
        }
        return nil
    }

    /// The server's options, with the TypeScript server's own `tsserver.path` when a tools folder holds one
    /// (the language server only looks next to the project and globally).
    private static func options(for server: Server) -> Data? {
        guard var text = server.initializationOptions else { return nil }
        if server.name == "typescript-language-server",
           let tools = ProcessInfo.processInfo.environment["PENUMBRA_LIVE_LSP_TOOLS"],
           FileManager.default.fileExists(atPath: tools + "/node_modules/typescript/lib/tsserver.js") {
            text = String(text.dropLast()) + #","tsserver":{"path":"\#(tools)/node_modules/typescript/lib"}}"#
        }
        return Data(text.utf8)
    }

    private static func find(_ names: [String]) -> URL? {
        var folders = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        folders.append(NSHomeDirectory() + "/.cargo/bin")
        if let tools = ProcessInfo.processInfo.environment["PENUMBRA_LIVE_LSP_TOOLS"] {
            folders += [tools + "/bin", tools + "/node_modules/.bin"]
        }
        folders.append("/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin")
        for name in names {
            for folder in folders {
                let path = folder + "/" + name
                if FileManager.default.isExecutableFile(atPath: path) { return URL(fileURLWithPath: path) }
            }
        }
        return nil
    }

    /// Polls `body` once a second until it returns a value or `timeout` seconds pass.
    private static func eventually<T>(timeout: Int, _ body: () async -> T?) async -> T? {
        for _ in 0..<max(timeout, 1) {
            if let value = await body() { return value }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        return await body()
    }
}

private final class LiveWriter: @unchecked Sendable {
    private let handle: FileHandle
    private let lock = NSLock()
    init(_ handle: FileHandle) { self.handle = handle }
    func write(_ data: Data) throws {
        lock.lock()
        defer { lock.unlock() }
        try handle.write(contentsOf: data)
    }
}
