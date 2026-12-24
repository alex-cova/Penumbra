import AppKit
import SwiftUI

/// The hex tab's content, laid over the pane's editor while a hex tab is selected.
@MainActor
final class IDEHexViewerView: NSView {
    private(set) var session: IDEHexSession?
    private var hosting: NSHostingView<IDEHexRootView>?

    override init(frame: CGRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = IDEAppearance.NSToken.editor.cgColor
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func show(_ session: IDEHexSession) {
        isHidden = false
        layer?.backgroundColor = IDEAppearance.NSToken.editor.cgColor
        self.session = session
        session.onFindClosed = { [weak self, weak session] in
            guard let self, self.session === session else {
                return
            }
            self.focus()
        }
        let root = IDEHexRootView(session: session)
        if let hosting {
            hosting.rootView = root
        } else {
            let host = NSHostingView(rootView: root)
            host.translatesAutoresizingMaskIntoConstraints = false
            addSubview(host)
            NSLayoutConstraint.activate([
                host.leadingAnchor.constraint(equalTo: leadingAnchor),
                host.trailingAnchor.constraint(equalTo: trailingAnchor),
                host.topAnchor.constraint(equalTo: topAnchor),
                host.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
            hosting = host
        }
    }

    func hide() {
        isHidden = true
    }

    func detach(_ closing: IDEHexSession) {
        guard closing === session else { return }
        hosting?.removeFromSuperview()
        hosting = nil
        session = nil
        isHidden = true
    }

    private static func canvas(in view: NSView) -> IDEHexCanvasView? {
        if let canvas = view as? IDEHexCanvasView {
            return canvas
        }
        for subview in view.subviews {
            if let canvas = canvas(in: subview) {
                return canvas
            }
        }
        return nil
    }

    func focus() {
        guard let hosting else { return }
        // The bytes, not the SwiftUI view around them: arrows and typing go to the canvas.
        hosting.layoutSubtreeIfNeeded()
        window?.makeFirstResponder(Self.canvas(in: hosting) ?? hosting)
    }
}
