import AppKit

/// The menu behind a right-click on an `.http` play button: Send, Repeated Requests, Benchmark, Copy as cURL, Stop.
@MainActor
enum IDEHTTPGutterMenu {
    static let sendTitle = "Send Request"
    static let repeatTitle = "Repeated Requests…"
    static let benchmarkTitle = "Benchmark…"
    static let copyCurlTitle = "Copy as cURL"
    static let stopTitle = "Stop"

    static func make(
        canStop: Bool,
        send: @escaping () -> Void,
        repeated: @escaping () -> Void,
        benchmark: @escaping () -> Void,
        copyCurl: @escaping () -> Void,
        stop: @escaping () -> Void
    ) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let sendItem = IDEClosureMenuItem(title: sendTitle, handler: send)
        sendItem.image = IDERunGutterMenu.symbol("play", color: .systemGreen)
        menu.addItem(sendItem)
        menu.addItem(IDEClosureMenuItem(title: repeatTitle, handler: repeated))
        menu.addItem(IDEClosureMenuItem(title: benchmarkTitle, handler: benchmark))
        menu.addItem(IDEClosureMenuItem(title: copyCurlTitle, handler: copyCurl))
        menu.addItem(.separator())
        let stopItem = IDEClosureMenuItem(title: stopTitle, handler: stop)
        stopItem.image = IDERunGutterMenu.symbol("stop.fill", color: .systemRed)
        stopItem.isEnabled = canStop
        menu.addItem(stopItem)
        return menu
    }

    static func titles(in menu: NSMenu) -> [String] {
        menu.items.filter { !$0.isSeparatorItem }.map(\.title)
    }

    static func popUp(_ menu: NSMenu, in view: NSView) {
        IDERunGutterMenu.popUp(menu, in: view)
    }
}
