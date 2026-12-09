import Foundation

/// The terminal views SwiftUI created for this window's tabs, weakly. A running shell keeps its
/// view alive, so closing the window has to end the shell itself rather than wait for SwiftUI to
/// dismantle the view. Views are never observed through this; it is a plain owner (F-11).
@MainActor
final class IDETerminalHostRegistry {
    private struct WeakHost {
        weak var host: IDETerminalHostView?
        var tabID: UUID
    }

    private var hosts: [WeakHost] = []

    /// Entries including dead ones. Tests use it to prove registration compacts.
    var count: Int { hosts.count }

    var isEmpty: Bool { hosts.isEmpty }

    func register(_ host: IDETerminalHostView, tabID: UUID = UUID()) {
        hosts.removeAll { $0.host == nil || $0.host === host }
        hosts.append(WeakHost(host: host, tabID: tabID))
    }

    /// The host SwiftUI created for `tabID`, if that view is still alive.
    func host(for tabID: UUID) -> IDETerminalHostView? {
        hosts.first { $0.tabID == tabID }?.host
    }

    /// The terminal shown now, if any.
    func activeHost() -> IDETerminalHostView? {
        hosts.compactMap(\.host).first { $0.isShownActive }
    }

    /// Every host still alive, including shells that are not the selected tab.
    func allHosts() -> [IDETerminalHostView] {
        hosts.compactMap(\.host)
    }

    /// Ends every shell and forgets every host.
    func terminateAll() {
        for entry in hosts {
            entry.host?.terminateProcess()
        }
        hosts.removeAll()
    }
}
