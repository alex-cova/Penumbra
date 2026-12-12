import EditorIntelligence
import Foundation
import JavaIntelligence
import SwiftIntelligence
import XCTest
@testable import Umbra

/// Where each ⌥↩ command goes, over a recording host and a throwaway profile store.
@MainActor
final class IDEInspectionControllerTests: XCTestCase, @unchecked Sendable {
    private final class FakeHost: IDEInspectionHost {
        var disabledRules: [(code: String, language: IDEInspectionLanguage)] = []
        var disabledIntentions: [String] = []
        var openedSettings: [IDEPreferencesDomain] = []
        var runCommands: [String] = []
        var injectCommands: [String] = []

        func disableInspection(code: String, language: IDEInspectionLanguage) { disabledRules.append((code, language)) }
        func disableIntention(_ id: String) { disabledIntentions.append(id) }
        func openSettings(_ domain: IDEPreferencesDomain) { openedSettings.append(domain) }
        func performRunCodeAction(_ command: CodeActionCommand) { runCommands.append(command.id) }
        func performInjectLanguageCommand(_ command: CodeActionCommand) { injectCommands.append(command.id) }
    }

    private var directory: URL!
    private var suiteName: String!
    private var suite: UserDefaults!
    private var originalDisabled: Set<String> = []
    private var originalSeverities: [String: String] = [:]
    private let preferences = IDEPreferences.shared
    private var inspections: IDEWorkspaceInspections!
    private var host: FakeHost!
    private var controller: IDEInspectionController!

    // The "Default" profile is the shared preference keys, so they are saved and put back.
    override func setUp() {
        super.setUp()
        MainActor.assumeIsolated {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("inspection-commands-\(UUID().uuidString)")
            suiteName = "umbra.test.\(UUID().uuidString)"
            suite = UserDefaults(suiteName: suiteName)
            originalDisabled = preferences.javaDisabledInspections
            originalSeverities = preferences.javaInspectionSeverities
            preferences.resetJavaInspections()
            let store = IDEInspectionProfiles(directory: directory, defaults: suite, preferences: preferences)
            inspections = IDEWorkspaceInspections(store: store, defaults: suite)
            host = FakeHost()
            controller = IDEInspectionController(inspections: inspections)
            controller.attach(host: host)
        }
    }

    override func tearDown() {
        MainActor.assumeIsolated {
            preferences.javaDisabledInspections = originalDisabled
            preferences.javaInspectionSeverities = originalSeverities
            suite.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: directory)
        }
        super.tearDown()
    }

    private func perform(_ id: String, _ arguments: [String] = []) {
        controller.performCodeActionCommand(CodeActionCommand(id: id, arguments: arguments))
    }

    func testInjectAndUnknownCommandsGoToTheHost() {
        perform(IDEManualInjectionCodeActionProvider.injectCommand)
        perform("umbra.run")
        XCTAssertEqual(host.injectCommands, [IDEManualInjectionCodeActionProvider.injectCommand])
        XCTAssertEqual(host.runCommands, ["umbra.run"])
    }

    func testSwiftDisableAsksTheHostAndQuietAndConfigureStayHere() {
        perform(SwiftInspectionCommand.disable, ["redundant-void-return"])
        perform(SwiftInspectionCommand.quiet, ["empty-catch"])
        perform(SwiftInspectionCommand.configure, ["force-unwrap"])

        XCTAssertEqual(host.disabledRules.map(\.code), ["redundant-void-return"])
        XCTAssertEqual(host.disabledRules.map(\.language), [.swift])
        XCTAssertEqual(inspections.activeSwiftProfile.resolution(of: .emptyCatch).severity, .noHighlighting)
        XCTAssertEqual(inspections.focusedRuleCode, "force-unwrap")
        XCTAssertEqual(host.openedSettings, [.swift])
    }

    func testJavaDisableEditsTheProfileAndConfigureOpensJavaSettings() throws {
        let rule = try XCTUnwrap(JavaInspectionRule(code: "string-comparison-identity"))
        perform(JavaInspectionCommand.disable, [rule.code])
        perform(JavaInspectionCommand.configure, [rule.code])

        XCTAssertTrue(inspections.activeProfile.disabled.contains(rule.code))
        XCTAssertEqual(inspections.focusedRuleCode, rule.code)
        XCTAssertEqual(host.openedSettings, [.java])
        XCTAssertTrue(host.runCommands.isEmpty)
    }

    func testAnUnknownIntentionDoesNothing() {
        perform(JavaIntentionCommand.disable, ["no-such-intention"])
        perform(JavaIntentionCommand.configure, ["no-such-intention"])
        XCTAssertTrue(host.disabledIntentions.isEmpty)
        XCTAssertNil(controller.focusedIntentionID)
        XCTAssertTrue(host.openedSettings.isEmpty)
    }
}
