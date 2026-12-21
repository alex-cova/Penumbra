import AppKit
import EditorIntelligence
import Foundation
import JavaIntelligence
import Penumbra

/// Sending the active .http request, showing its response and the GraphQL schema.
extension IDEWorkspace {

    public func sendActiveHTTPRequest() {
        guard runEligibility.httpFileCanSend else {
            return
        }
        let host = host(for: workbench.activePaneID)
        let textView = host.textView
        let fileURL = workbench.activePane.selectedDocument?.url
        showHTTPResponse()
        Task { @MainActor [weak self, weak textView] in
            await self?.saveHTTPFileBeforeSending(at: fileURL)
            guard let self, let textView else {
                return
            }
            self.httpSupport.send(
                text: textView.text,
                caretUTF16Offset: textView.selectedRange.location,
                fileURL: fileURL
            )
        }
    }

    /// Writes the `.http` file's unsaved edits before a request is sent, so the file on disk is the
    /// one that was sent. A file with no name yet is left alone: a save panel would interrupt the
    /// request. The request itself is read from the buffer, so it is sent even when the save is
    /// cancelled (the overwrite prompt) or fails.
    func saveHTTPFileBeforeSending(at url: URL?) async {
        guard let url, let (_, document) = paneAndDocument(matching: url),
              document.isDirty, document.contentKind == .text
        else { return }
        if document === workbench.activePane.selectedDocument {
            await saveActiveDocument()
        } else {
            _ = await saveBuffer(at: url)
        }
    }

    func showHTTPResponse() {
        bottomTabs.show(.http)
    }

    /// Right-click on the play button for the request that starts on `line`.
    func showHTTPGutterMenu(atLine line: Int, from textView: TextView, fileURL: URL?) {
        guard HTTPRequestParser.requestLocations(in: textView.text).contains(where: { $0.startLine == line }) else {
            return
        }
        let menu = IDEHTTPGutterMenu.make(
            canStop: httpSupport.isSending,
            send: { [weak self, weak textView] in
                guard let self, let textView else { return }
                self.sendHTTPRequest(atLine: line, from: textView, fileURL: fileURL)
            },
            repeated: { [weak self] in
                self?.presentHTTPLoadSheet(.repeated, line: line, fileURL: fileURL)
            },
            benchmark: { [weak self] in
                self?.presentHTTPLoadSheet(.benchmark, line: line, fileURL: fileURL)
            },
            copyCurl: { [weak self, weak textView] in
                guard let self, let textView else { return }
                self.copyHTTPRequestAsCurl(atLine: line, from: textView, fileURL: fileURL)
            },
            stop: { [weak self] in
                self?.httpSupport.cancel()
            }
        )
        IDEHTTPGutterMenu.popUp(menu, in: textView)
    }

    func presentHTTPLoadSheet(_ kind: IDEHTTPLoadDraft.Kind, line: Int, fileURL: URL?) {
        httpSupport.presentLoadSheet(kind: kind, line: line, fileURL: fileURL)
    }

    /// Tools ▸ HTTP: Repeated Requests / Benchmark for the request at the caret.
    func presentActiveHTTPLoadSheet(_ kind: IDEHTTPLoadDraft.Kind) {
        guard runEligibility.httpFileCanSend else { return }
        let textView = host(for: workbench.activePaneID).textView
        let caret = textView.selectedRange.location
        let locations = HTTPRequestParser.requestLocations(in: textView.text)
        let line = locations.first(where: { $0.utf16Range.contains(caret) })?.startLine
            ?? locations.first?.startLine
        guard let line else { return }
        presentHTTPLoadSheet(kind, line: line, fileURL: workbench.activePane.selectedDocument?.url)
    }

    func startHTTPRepeat(line: Int, fileURL: URL?, options: HTTPRepeatOptions) {
        startHTTPLoad(line: line, fileURL: fileURL) { support, text, caret, url in
            support.repeatRequests(text: text, caretUTF16Offset: caret, fileURL: url, options: options)
        }
    }

    func startHTTPBenchmark(line: Int, fileURL: URL?, options: HTTPBenchmarkOptions) {
        startHTTPLoad(line: line, fileURL: fileURL) { support, text, caret, url in
            support.benchmark(text: text, caretUTF16Offset: caret, fileURL: url, options: options)
        }
    }

    private func startHTTPLoad(
        line: Int,
        fileURL: URL?,
        run: @escaping (IDEHTTPSupport, String, Int, URL?) -> Void
    ) {
        showHTTPResponse()
        Task { @MainActor [weak self] in
            await self?.saveHTTPFileBeforeSending(at: fileURL)
            guard let self else { return }
            let textView: TextView
            if let fileURL, let (pane, _) = self.paneAndDocument(matching: fileURL) {
                textView = self.host(for: pane.id).textView
            } else {
                textView = self.host(for: self.workbench.activePaneID).textView
            }
            let text = textView.text
            guard let location = HTTPRequestParser.requestLocations(in: text).first(where: { $0.startLine == line }) else {
                self.httpSupport.reportLoadError("No HTTP request found on that line.")
                return
            }
            run(self.httpSupport, text, location.utf16Range.lowerBound, fileURL)
        }
    }

    /// A hover window's action button. `###@scheme:` hovers offer opening the schema beside
    /// the `.http` file; anything else is ignored.
    func handleHoverAction(_ action: HoverAction) {
        guard action.id == HTTPSchemaHoverProvider.openActionID,
              let raw = action.arguments.first,
              let url = URL(string: raw)
        else { return }
        openGraphQLSchema(url)
    }

    /// Opens a `###@scheme:` schema in the editor to the right: a schema file opens as-is, a
    /// remote endpoint opens as a preview tab with the fetched schema's types.
    func openGraphQLSchema(_ url: URL) {
        if url.isFileURL {
            Task { await openDocument(from: url, inRightSplit: true) }
            return
        }
        let request = GraphQLSchemaRequest(url: url, headers: schemaHeaders(for: url))
        let title = "Schema — \(url.host ?? url.lastPathComponent)"
        let store = httpSupport.graphQLSchemas
        Task {
            if let schema = await store.schema(for: request) {
                openUntitled(
                    displayName: title,
                    text: GraphQLSchemaText.fullText(for: schema, source: url.absoluteString),
                    inRightSplit: true,
                    languageIdentifier: "graphql"
                )
                return
            }
            let text: String
            do {
                let schema = try await store.refresh(request)
                text = GraphQLSchemaText.fullText(for: schema, source: url.absoluteString)
            } catch {
                text = "# Could not load the schema from \(url.absoluteString).\n# \(error.localizedDescription)"
            }
            openUntitled(displayName: title, text: text, inRightSplit: true, languageIdentifier: "graphql")
        }
    }

    /// The headers of the first request below the `###@scheme:` line naming `url`, so an
    /// authenticated endpoint's preview sends what the endpoint expects. Empty when the caret
    /// is not under a matching directive.
    private func schemaHeaders(for url: URL) -> [String: String] {
        let textView = host(for: workbench.activePaneID).textView
        let text = textView.text
        let fileURL = workbench.activePane.selectedDocument?.url
        httpSupport.reloadEnvironments(fileURL: fileURL)
        guard let directive = HTTPGraphQLDirective.directive(in: text, caretUTF16: textView.selectedRange.location),
              case .success(let request) = GraphQLSchemaResolver.resolve(
                  directive,
                  in: text,
                  fileURL: fileURL,
                  globals: httpSupport.substitutionGlobals()
              ),
              request.url == url
        else { return [:] }
        return request.headers
    }

    /// Copies the request at `line` as a `curl` command, after variables are substituted.
    func copyHTTPRequestAsCurl(atLine line: Int, from textView: TextView, fileURL: URL?) {
        let text = textView.text
        guard let location = HTTPRequestParser.requestLocations(in: text).first(where: { $0.startLine == line }),
              let command = httpSupport.curlCommand(
                  text: text,
                  caretUTF16Offset: location.utf16Range.lowerBound,
                  fileURL: fileURL
              ) else { return }
        copyHTTPCurl(command)
    }

    /// Tools ▸ HTTP: send every request in the file, in order.
    func runAllHTTPRequests() {
        guard runEligibility.httpFileCanSend else { return }
        let textView = host(for: workbench.activePaneID).textView
        let fileURL = workbench.activePane.selectedDocument?.url
        showHTTPResponse()
        Task { @MainActor [weak self, weak textView] in
            await self?.saveHTTPFileBeforeSending(at: fileURL)
            guard let self, let textView else { return }
            self.httpSupport.runAll(text: textView.text, fileURL: fileURL)
        }
    }

    /// Tools ▸ HTTP: Copy as cURL for the request at the caret.
    func copyActiveHTTPRequestAsCurl() {
        guard runEligibility.httpFileCanSend else { return }
        let textView = host(for: workbench.activePaneID).textView
        let fileURL = workbench.activePane.selectedDocument?.url
        let text = textView.text
        let caret = textView.selectedRange.location
        let locations = HTTPRequestParser.requestLocations(in: text)
        let line = locations.first(where: { $0.utf16Range.contains(caret) })?.startLine
            ?? locations.first?.startLine
        guard let line else { return }
        copyHTTPRequestAsCurl(atLine: line, from: textView, fileURL: fileURL)
    }

    func copyLastHTTPRequestAsCurl() {
        guard let command = httpSupport.curlCommand() else { return }
        copyHTTPCurl(command)
    }

    func copyHTTPBenchmarkMarkdown() {
        guard let markdown = httpSupport.benchmarkMarkdown() else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(markdown, forType: .string)
    }

    func saveHTTPBenchmarkJSON() {
        saveHTTPBenchmarkExport("json")
    }

    func saveHTTPBenchmarkCSV() {
        saveHTTPBenchmarkExport("csv")
    }

    private func saveHTTPBenchmarkExport(_ ext: String) {
        guard let export = httpSupport.benchmarkExport(extension: ext) else { return }
        try? FileManager.default.createDirectory(
            at: export.url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? export.data.write(to: export.url, options: .atomic)
    }

    /// Opens the previous history body beside the current one.
    func compareHTTPResponseWithPrevious() {
        guard let pair = httpSupport.comparePair() else { return }
        openHTTPResponseDiff(pair, title: "HTTP Response (Previous ↔ Current)")
    }

    /// Opens the saved `>>` body beside the current one.
    func compareHTTPResponseWithSavedFile() {
        guard let pair = httpSupport.savedFileComparePair() else { return }
        openHTTPResponseDiff(pair, title: "HTTP Response (Saved ↔ Current)")
    }

    private func openHTTPResponseDiff(_ pair: HTTPResponseComparePair, title: String) {
        diffs.openDiff(IDEDiffRequest(
            left: IDEDiffSide(source: .text(pair.previous), title: pair.previousTitle),
            right: IDEDiffSide(source: .text(pair.current), title: pair.currentTitle),
            filePath: nil,
            title: title
        ))
    }

    private func copyHTTPCurl(_ command: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(command, forType: .string)
    }

    /// HTTP: Refresh GraphQL Schema.
    func refreshGraphQLSchema() {
        let textView = host(for: workbench.activePaneID).textView
        showHTTPResponse()
        httpSupport.refreshSchema(
            text: textView.text,
            caretUTF16Offset: textView.selectedRange.location,
            fileURL: workbench.activePane.selectedDocument?.url
        )
    }
}
