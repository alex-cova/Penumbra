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
        guard let directive = HTTPGraphQLDirective.directive(in: text, caretUTF16: textView.selectedRange.location),
              case .success(let request) = GraphQLSchemaResolver.resolve(
                  directive,
                  in: text,
                  fileURL: workbench.activePane.selectedDocument?.url,
                  globals: httpSupport.globals.snapshot()
              ),
              request.url == url
        else { return [:] }
        return request.headers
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
