import AppKit

/// How a window's questions reach the user. `IDEWorkspace` asks through its own presenter, so a
/// test can record what was asked and answer it without a modal alert.
@MainActor
protocol IDEAlertPresenting: AnyObject {
    /// The index of the chosen button, from a sheet on `window` or a modal alert without one.
    func present(_ alert: inout IDEAlert, in window: NSWindow?) async -> Int
    /// The index of the chosen button, for code that cannot continue without the answer.
    func runModal(_ alert: inout IDEAlert) -> Int
}

extension IDEAlertPresenting {
    /// Whether the user chose the confirming button.
    func confirms(_ alert: inout IDEAlert) -> Bool {
        runModal(&alert) == alert.confirmIndex
    }

    func confirms(_ alert: inout IDEAlert, in window: NSWindow?) async -> Bool {
        await present(&alert, in: window) == alert.confirmIndex
    }

    /// One text field; what was typed, trimmed, or nil on Cancel.
    func promptForText(
        _ title: String, detail: String? = nil, initial: String = "", placeholder: String? = nil,
        confirm: String, isMonospaced: Bool = false, width: CGFloat = 280
    ) -> String? {
        var (alert, field) = IDEAlert.textPrompt(
            title, detail: detail, initial: initial, placeholder: placeholder, confirm: confirm,
            isMonospaced: isMonospaced, width: width)
        guard runModal(&alert) == 0 else {
            return nil
        }
        return field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func promptForText(
        _ title: String, detail: String? = nil, initial: String = "", placeholder: String? = nil,
        confirm: String, isMonospaced: Bool = false, width: CGFloat = 280, in window: NSWindow?
    ) async -> String? {
        var (alert, field) = IDEAlert.textPrompt(
            title, detail: detail, initial: initial, placeholder: placeholder, confirm: confirm,
            isMonospaced: isMonospaced, width: width)
        guard await present(&alert, in: window) == 0 else {
            return nil
        }
        return field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// The real alerts.
final class IDESystemAlertPresenter: IDEAlertPresenting {
    func present(_ alert: inout IDEAlert, in window: NSWindow?) async -> Int {
        await alert.present(in: window)
    }

    func runModal(_ alert: inout IDEAlert) -> Int {
        alert.runModal()
    }
}
