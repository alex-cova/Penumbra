import EditorIntelligence
import XCTest
@testable import Umbra

/// The hierarchy tabs over a recording host: no window, no editors.
@MainActor
final class IDEHierarchyControllerTests: XCTestCase {
    private final class FakeHost: FakeEditorWindow, IDEHierarchyHost {
        var activeLanguageIdentifier: String? = "plain"
        let languages = LanguageServiceRegistry(services: [])
        var shown: [IDEBottomPanelTab] = []
        var focused: [IDEBottomPanelTab] = []
        var deselected: [IDEBottomPanelTab] = []
        weak var controller: IDEHierarchyController?

        func openNavigationLocation(_ location: Location) -> Bool { true }
        func showBottomTab(_ tab: IDEBottomPanelTab) { shown.append(tab) }
        func showAndFocusBottomTab(_ tab: IDEBottomPanelTab) { focused.append(tab) }
        func deselectBottomTab(_ tab: IDEBottomPanelTab) { deselected.append(tab) }
        func isBottomTabAvailable(_ tab: IDEBottomPanelTab) -> Bool {
            guard let controller else { return false }
            return tab == .typeHierarchy
                ? controller.typeHierarchy.hasContent || !controller.typePins.isEmpty
                : controller.callHierarchy.hasContent || !controller.callPins.isEmpty
        }
    }

    private var host: FakeHost!
    private var controller: IDEHierarchyController!

    override func setUp() async throws {
        host = FakeHost()
        controller = IDEHierarchyController()
        controller.attach(host: host)
        host.controller = controller
    }

    private var root: HierarchyItem { HierarchyItem(id: "A", name: "A", kind: .classType, origin: .project) }

    func testALanguageWithNoProviderSaysSoInTheTab() {
        XCTAssertTrue(controller.showTypeHierarchy())
        XCTAssertTrue(controller.showCallHierarchy())
        XCTAssertNotNil(controller.typeHierarchy.message)
        XCTAssertNotNil(controller.callHierarchy.message)
        XCTAssertEqual(host.shown, [.typeHierarchy, .callHierarchy])
    }

    func testANewRequestGoesBackToTheLiveView() {
        controller.typeHierarchy.show(root: root, file: nil)
        controller.pinTypeHierarchy()
        controller.typePins.selectedID = controller.typePins.pins.first?.id
        XCTAssertFalse(controller.visibleTypeHierarchy === controller.typeHierarchy)

        controller.showTypeHierarchy()

        XCTAssertNil(controller.typePins.selectedID)
        XCTAssertTrue(controller.visibleTypeHierarchy === controller.typeHierarchy)
    }

    func testClosingTheLastHierarchyDeselectsTheTab() {
        controller.typeHierarchy.show(root: root, file: nil)
        controller.pinTypeHierarchy()
        controller.typeHierarchy.clear()

        controller.unpinTypeHierarchy(controller.typePins.pins[0].id)

        XCTAssertEqual(host.deselected, [.typeHierarchy])
    }

    func testClosingWhileAPinRemainsKeepsTheTab() {
        controller.typeHierarchy.show(root: root, file: nil)
        controller.pinTypeHierarchy()
        // Pinning selects the copy; close the live view beside it.
        controller.typePins.selectedID = nil

        controller.closeTypeHierarchy()

        XCTAssertTrue(host.deselected.isEmpty)
        XCTAssertFalse(controller.typePins.isEmpty)
    }

    func testCloseAllDropsLiveAndPinned() {
        controller.typeHierarchy.show(root: root, file: nil)
        controller.pinTypeHierarchy()
        controller.callHierarchy.show(message: "x")

        controller.closeAllHierarchies()

        XCTAssertFalse(controller.typeHierarchy.hasContent)
        XCTAssertFalse(controller.callHierarchy.hasContent)
        XCTAssertTrue(controller.typePins.isEmpty)
        XCTAssertEqual(host.deselected, [.typeHierarchy, .callHierarchy])
    }
}
