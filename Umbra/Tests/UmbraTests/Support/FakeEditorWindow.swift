import AppKit
import Foundation
@testable import Umbra

/// Stands in for the window operations a feature controller's host asks for (`IDEProjectRoot`,
/// `IDEWindowAccess`, `IDEProblemReporting`, `IDEEditorAccess`, `IDEEditorNavigation`), recording what
/// the controller did. A test's fake host subclasses it and adds the feature's own members.
@MainActor
class FakeEditorWindow: IDEProjectRoot, IDEWindowAccess, IDEProblemReporting, IDEEditorAccess, IDEEditorNavigation {
    var projectRootURL: URL?
    var window: NSWindow? { nil }
    let alertPresenter: any IDEAlertPresenting = IDESystemAlertPresenter()
    var openBuffers: [URL: String] = [:]
    var activeEditor: IDEEditorHandle? { nil }
    var visibleEditors: [IDEEditorHandle] { [] }
    private(set) var problems: [String] = []
    private(set) var revealed: [(file: URL, line: Int, selectsLine: Bool)] = []
    private(set) var opened: [URL] = []

    init(root: URL? = nil) { projectRootURL = root }

    func openBufferText(for url: URL) -> String? { openBuffers[url] }
    func reportRunProblem(_ message: String) { problems.append(message) }
    func revealSource(file: URL, line: Int, selectsLine: Bool) { revealed.append((file, line, selectsLine)) }
    func openSource(file: URL) async { opened.append(file) }
}
