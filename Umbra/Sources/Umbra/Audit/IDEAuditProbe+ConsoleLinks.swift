#if DEBUG || UMBRA_AUDIT_PROBE
import AppKit
import Foundation

extension IDEAuditProbe {
    /// A click on a file location a console printed: finds the console's text view in the window, takes the link to
    /// `file` (its last path component, the `count`th) and delivers it through the text view's delegate, as a click does.
    static func clickConsoleLink(file: String?, count: Int, in workspace: IDEWorkspace) -> [String: Any] {
        func textViews(in view: NSView) -> [NSTextView] {
            ((view as? NSTextView).map { [$0] } ?? []) + view.subviews.flatMap(textViews(in:))
        }
        guard let content = workspace.window?.contentView else { return ["ok": false, "error": "no window"] }
        var links: [(view: NSTextView, url: URL, location: Int, text: String)] = []
        for view in textViews(in: content) {
            guard let storage = view.textStorage else { continue }
            storage.enumerateAttribute(.link, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
                guard let url = value as? URL, url.scheme == "umbra-location" else { return }
                links.append((view, url, range.location, (storage.string as NSString).substring(with: range)))
            }
        }
        let wanted = links.filter { file == nil || URL(fileURLWithPath: IDEConsoleLocations.location(from: $0.url)?.path ?? "").lastPathComponent == file }
        guard let link = wanted.dropFirst(count).first else {
            return ["ok": false, "error": "no console link", "links": links.map(\.text), "wanted": file ?? ""]
        }
        let target = IDEConsoleLocations.location(from: link.url)
        let handled = link.view.delegate?.textView?(link.view, clickedOnLink: link.url, at: link.location) ?? false
        return ["ok": handled, "linkText": link.text, "expectedLine": target?.line ?? 0, "expectedColumn": target?.column ?? 0,
                "expectedFile": URL(fileURLWithPath: target?.path ?? "").lastPathComponent, "linkCount": links.count]
    }
}
#endif
