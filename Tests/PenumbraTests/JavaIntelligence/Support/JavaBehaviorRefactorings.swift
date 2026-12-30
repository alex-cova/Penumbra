import EditorIntelligence
@testable import JavaIntelligence
import XCTest

/// The refactorings the behavior tests run on a fixture's `€` marker.
extension JavaReferenceFixture {
    /// `members` inside `p.Main`, whose `main` calls `run()`.
    func addMain(_ members: String) throws {
        try add("p/Main.java", """
        package p;

        public class Main {
            public static void main(String[] args) {
                run();
            }

        \(members)
        }
        """)
    }

    /// Indexes the files and returns the document holding the marker, with the caret on it.
    private func markedDocument() async throws -> (JavaReferenceEnvironment, Document) {
        let environment = try await build()
        let location = try XCTUnwrap(caretLocation)
        let source = try XCTUnwrap(sources[location.file])
        let position = JavaNavigationText.position(utf16Offset: location.utf16Offset, in: source)
        let document = Document(
            url: url(location.file), displayName: location.file,
            contentSnapshot: TextSnapshot(version: 0, text: source),
            selection: Selection(range: EditorIntelligence.TextRange(start: position, end: position)),
            cursor: Cursor(position: position), viewport: Viewport(x: 0, y: 0, width: 100, height: 100),
            languageIdentifier: "java"
        )
        return (environment, document)
    }

    func rename(to newName: String) async throws -> RenamePlan {
        let (environment, document) = try await markedDocument()
        let provider = JavaRenameProvider(
            index: environment.index, indexPaths: JavaIndexPaths(root: root.appendingPathComponent("cache")),
            candidates: JavaTextScanCandidateSource()
        )
        await provider.setRoots([root])
        let context = NavigationContext(document: document, cursor: document.cursor, selection: document.selection)
        return try await provider.rename(context, to: newName)
    }

    func changeSignature(
        of name: String, to parameters: [JavaSignatureParameter], delegate: Bool = false
    ) async throws -> WorkspaceEditPlan {
        let (environment, document) = try await markedDocument()
        let provider = JavaRefactoringProvider(
            index: environment.index, indexPaths: JavaIndexPaths(root: root.appendingPathComponent("cache")),
            candidates: JavaTextScanCandidateSource()
        )
        await provider.setRoots([root])
        let context = RefactoringContext(document: document, cursor: document.cursor, selection: document.selection)
        return try await provider.plan(
            .changeSignature, context: context,
            parameters: ["newName": name, "parameters": JavaSignatureChange.json(parameters), "delegate": String(delegate)]
        )
    }
}
