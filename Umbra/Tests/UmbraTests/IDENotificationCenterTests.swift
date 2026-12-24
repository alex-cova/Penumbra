import XCTest
@testable import Umbra

@MainActor
final class IDENotificationCenterTests: XCTestCase, @unchecked Sendable {
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        MainActor.assumeIsolated {
            suiteName = "IDENotificationCenterTests.\(UUID().uuidString)"
            defaults = UserDefaults(suiteName: suiteName)
        }
    }

    override func tearDown() {
        MainActor.assumeIsolated {
            defaults.removePersistentDomain(forName: suiteName)
            defaults = nil
        }
        super.tearDown()
    }

    private func makeCenter(toastDuration: Duration = .seconds(60)) -> IDENotificationCenter {
        IDENotificationCenter(defaults: defaults, toastDuration: toastDuration)
    }

    func testNewestNotificationComesFirst() {
        let center = makeCenter()
        center.post("first")
        center.post("second")
        XCTAssertEqual(center.items.map(\.title), ["second", "first"])
    }

    func testListIsCappedAtCapacity() {
        let center = makeCenter()
        for index in 0..<(IDENotificationCenter.capacity + 5) {
            center.post("n\(index)")
        }
        XCTAssertEqual(center.items.count, IDENotificationCenter.capacity)
        XCTAssertEqual(center.items.first?.title, "n\(IDENotificationCenter.capacity + 4)")
    }

    func testPostBecomesTheToast() {
        let center = makeCenter()
        center.post("built", severity: .success)
        XCTAssertEqual(center.toast?.title, "built")
    }

    func testDisabledCategoryIsNotRecorded() {
        let center = makeCenter()
        center.setCategory(.git, enabled: false)
        center.post("pushed", category: .git)
        center.post("synced", category: .gradle)
        XCTAssertEqual(center.items.map(\.title), ["synced"])
    }

    func testDisablingACategoryDropsItsExistingEntries() {
        let center = makeCenter()
        center.post("pushed", category: .git, severity: .error)
        center.post("synced", category: .gradle)
        center.setCategory(.git, enabled: false)
        XCTAssertEqual(center.items.map(\.title), ["synced"])
        XCTAssertEqual(center.toast?.title, "synced")
    }

    func testMutedCenterRecordsWithoutAnnouncing() {
        let center = makeCenter()
        center.isMuted = true
        center.post("synced")
        XCTAssertEqual(center.items.count, 1)
        XCTAssertNil(center.toast)
    }

    func testOpeningThePanelClearsTheToastAndSuppressesNewOnes() {
        let center = makeCenter()
        center.post("one")
        center.setPanelPresented(true)
        XCTAssertNil(center.toast)
        center.post("two")
        XCTAssertNil(center.toast)
        XCTAssertEqual(center.items.count, 2)
    }

    func testInfoToastFadesButAnErrorToastStays() async throws {
        let center = makeCenter(toastDuration: .milliseconds(30))
        center.post("done", severity: .success)
        XCTAssertNotNil(center.toast)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertNil(center.toast)
        XCTAssertEqual(center.items.count, 1, "fading the toast keeps the entry")

        center.post("broken", severity: .error)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(center.toast?.title, "broken")
    }

    func testRemoveAndClear() {
        let center = makeCenter()
        center.post("a", severity: .error)
        center.post("b")
        let first = center.items[1]
        center.remove(first.id)
        XCTAssertEqual(center.items.map(\.title), ["b"])
        center.clear()
        XCTAssertTrue(center.items.isEmpty)
        XCTAssertNil(center.toast)
    }

    func testSettingsPersistAcrossInstances() {
        let center = makeCenter()
        center.isMuted = true
        center.setCategory(.git, enabled: false)

        let reloaded = makeCenter()
        XCTAssertTrue(reloaded.isMuted)
        XCTAssertFalse(reloaded.isEnabled(.git))
        XCTAssertTrue(reloaded.isEnabled(.gradle))
    }

    /// Each window has its own center (toasts belong to the window they came from), but Do Not
    /// Disturb and the category switches are app-wide: a change in one follows in the others without
    /// a restart.
    private func letDefaultsChangesArrive() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    }

    func testDoNotDisturbInOneWindowReachesTheOtherWindow() {
        let windowA = makeCenter()
        let windowB = makeCenter()
        XCTAssertFalse(windowB.isMuted)

        windowA.isMuted = true
        letDefaultsChangesArrive()

        XCTAssertTrue(windowB.isMuted)

        windowB.isMuted = false
        letDefaultsChangesArrive()

        XCTAssertFalse(windowA.isMuted)
    }

    func testTurningACategoryOffInOneWindowTurnsItOffInTheOtherAndClearsItsEntries() {
        let windowA = makeCenter()
        let windowB = makeCenter()
        windowB.post("pushed", category: .git)
        windowB.post("built", category: .gradle)

        windowA.setCategory(.git, enabled: false)
        letDefaultsChangesArrive()

        XCTAssertFalse(windowB.isEnabled(.git))
        XCTAssertEqual(windowB.items.map(\.title), ["built"])
        windowB.post("again", category: .git)
        XCTAssertEqual(windowB.items.map(\.title), ["built"], "a disabled category is not recorded")
    }

    func testEntriesAndToastsStayInTheirOwnWindow() {
        let windowA = makeCenter()
        let windowB = makeCenter()

        windowA.post("only here")
        letDefaultsChangesArrive()

        XCTAssertEqual(windowA.items.map(\.title), ["only here"])
        XCTAssertTrue(windowB.items.isEmpty)
        XCTAssertNil(windowB.toast)
    }

    func testRevealInFinderNotificationCarriesALink() {
        let center = makeCenter()
        center.post("PDF saved", detail: "Notes.pdf in Documents", severity: .success, action: .revealInFinder("/tmp/Notes.pdf"))
        XCTAssertEqual(center.items.first?.action, .revealInFinder("/tmp/Notes.pdf"))
        XCTAssertEqual(center.items.first?.action?.linkTitle, "Reveal in Finder")
        XCTAssertNil(IDENotificationAction.openFile("/tmp/a").linkTitle, "other actions show no link")
    }

    // MARK: Unseen count (the bell's badge)

    func testEntriesPostedWhilePanelIsClosedCountAsUnseen() {
        let center = makeCenter()
        XCTAssertEqual(center.unseenCount, 0)
        XCTAssertEqual(center.bellSymbol, "bell")
        center.post("one")
        center.post("two")
        XCTAssertEqual(center.unseenCount, 2)
        XCTAssertEqual(center.bellSymbol, "bell", "the count badge says what is new")
    }

    func testOpeningThePanelSeesEverythingButKeepsTheEntries() {
        let center = makeCenter()
        center.post("one")
        center.post("two")
        center.setPanelPresented(true)
        XCTAssertEqual(center.unseenCount, 0)
        XCTAssertEqual(center.items.count, 2, "seen is not dismissed")
        XCTAssertEqual(center.bellSymbol, "bell.badge", "seen entries still wait")
    }

    func testEntriesPostedWhilePanelIsOpenAreSeenAtOnce() {
        let center = makeCenter()
        center.setPanelPresented(true)
        center.post("while open")
        XCTAssertEqual(center.unseenCount, 0)
        center.setPanelPresented(false)
        center.post("after close")
        XCTAssertEqual(center.unseenCount, 1)
    }

    func testDismissingAndClearingLowerTheUnseenCount() {
        let center = makeCenter()
        center.post("one")
        center.post("two")
        center.remove(center.items[0].id)
        XCTAssertEqual(center.unseenCount, 1)
        center.clear()
        XCTAssertEqual(center.unseenCount, 0)
        XCTAssertEqual(center.bellSymbol, "bell")
    }

    func testTurningACategoryOffDropsItsUnseenEntries() {
        let center = makeCenter()
        center.post("git", category: .git)
        center.post("general")
        center.setCategory(.git, enabled: false)
        XCTAssertEqual(center.unseenCount, 1)
    }

    func testTheUnseenCountSurvivesTheCapacityTrim() {
        let center = makeCenter()
        for index in 0..<(IDENotificationCenter.capacity + 5) { center.post("n\(index)") }
        XCTAssertEqual(center.unseenCount, IDENotificationCenter.capacity)
    }

    func testThePanelReportsOnlyRealChanges() {
        let center = makeCenter()
        var changes: [Bool] = []
        center.onPanelPresentedChange = { changes.append($0) }
        center.setPanelPresented(false)
        center.togglePanel()
        center.setPanelPresented(true)
        center.setPanelPresented(false)
        center.setPanelPresented(false)
        XCTAssertEqual(changes, [true, false])
    }
}
