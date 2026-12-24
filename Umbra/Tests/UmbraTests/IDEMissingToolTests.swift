@testable import Umbra
import XCTest

/// A message about a missing tool has to say what to do, in words a user can act on.
@MainActor
final class IDEMissingToolTests: XCTestCase {
    private var messages: [String] {
        [
            IDEMissingTool.swift, IDEMissingTool.xcodebuild, IDEMissingTool.lldb, IDEMissingTool.xctest,
            IDEMissingTool.xctrace, IDEMissingTool.swiftFormat, IDEMissingTool.gradle, IDEMissingTool.maven,
            IDEMissingTool.jdk, IDEMissingTool.node, IDEMissingTool.javaScriptDebugger,
            IDEMissingTool.packageManager("npm"), IDEMissingTool.packageManager("pnpm")
        ]
    }

    func testEveryMessageSaysHowToGetTheTool() {
        for message in messages {
            XCTAssertTrue(message.localizedCaseInsensitiveContains("install") || message.contains("Download"), message)
            XCTAssertGreaterThan(message.components(separatedBy: ". ").count, 1, "only names the problem: \(message)")
        }
    }

    func testThePackageManagerIsNamed() {
        XCTAssertTrue(IDEMissingTool.packageManager("pnpm").contains("pnpm"))
        XCTAssertTrue(IDEMissingTool.packageManager("npm").contains("Node.js"))
    }

    func testTheSettingsItPointsToExist() {
        let pages = Set(IDEPreferencesDomain.ordered(with: IDELanguageModules.preferencePanes.map(\.domain)).map(\.title))
        for message in messages {
            for page in message.components(separatedBy: " Settings ▸ ").dropFirst() where !message.contains("Xcode ▸ Settings") {
                let title = page.prefix { $0.isLetter }
                XCTAssertTrue(pages.contains(String(title)), "\(title) is not a Settings page: \(message)")
            }
        }
    }

    /// The Git options are a section of the Project page, which nothing in its title says.
    func testSearchingSettingsForGitFindsTheProjectPage() {
        for term in ["git", "version control", "protected branches", "rebase"] {
            XCTAssertTrue(IDEPreferencesDomain.project.matches(term), term)
        }
        XCTAssertTrue(IDEPreferencesDomain.general.matches("AI Mode"))
        XCTAssertFalse(IDEPreferencesDomain.project.matches("hugging face"))
    }
}
