import SwiftUI

/// Fits the side panels showing in one window row beside its center column.
///
/// The widths the user chose are stored as they are; what is drawn, and how far a handle can be
/// dragged, comes from here, so a smaller window narrows the panels and a larger one gives the
/// chosen widths back. When the panels do not fit, the widest gives way first.
struct IDESidePanelFit {
    enum Panel: Hashable {
        case chatSplit, sidebar, swiftUIPreview, agent, project, aiSidebar, aiInspector
    }

    struct Entry {
        var panel: Panel
        var width: Double
        var minWidth = IDEAppearance.Spacing.sidebarMinWidth
    }

    private let entries: [Entry]
    let widths: [Panel: Double]
    /// What the panels may take together; nil until the row has been measured.
    private let budget: Double?

    init(rowWidth: Double, panels: [Entry]) {
        entries = panels
        let chosen = panels.map { max($0.width, $0.minWidth) }
        guard rowWidth > 0 else {
            budget = nil
            widths = Dictionary(uniqueKeysWithValues: zip(panels.map(\.panel), chosen))
            return
        }
        // One gap at each window edge and one per panel, between it and the center column.
        let gaps = IDEAppearance.Spacing.panelGap * Double(panels.count + 2)
        let budget = rowWidth - gaps - IDEAppearance.Spacing.editorMinLength
        self.budget = budget

        func capped(at cap: Double) -> [Double] {
            zip(panels, chosen).map { entry, width in min(width, max(cap, entry.minWidth)) }
        }
        var fitted = chosen
        if chosen.reduce(0, +) > budget {
            // The largest common cap under which the panels fit.
            var low = 0.0
            var high = chosen.max() ?? 0
            for _ in 0..<40 {
                let middle = (low + high) / 2
                if capped(at: middle).reduce(0, +) > budget {
                    high = middle
                } else {
                    low = middle
                }
            }
            fitted = capped(at: low).map { $0.rounded(.down) }
        }
        widths = Dictionary(uniqueKeysWithValues: zip(panels.map(\.panel), fitted))
    }

    /// The width to draw `panel` at. `stored` is returned for a panel that is not showing.
    func width(of panel: Panel, stored: Double) -> Double {
        widths[panel] ?? stored
    }

    /// How wide `panel` can be dragged with the other panels as they are drawn now.
    func maxWidth(of panel: Panel) -> Double {
        guard let budget, let entry = entries.first(where: { $0.panel == panel }) else {
            return IDEAppearance.Spacing.sidebarMaxWidth
        }
        let others = widths.reduce(0) { $1.key == panel ? $0 : $0 + $1.value }
        return min(IDEAppearance.Spacing.sidebarMaxWidth, max(entry.minWidth, budget - others))
    }

    /// For the panel's resize handle: a drag starts from the width on screen and writes the stored one.
    @MainActor
    func binding(_ panel: Panel, _ stored: Binding<Double>) -> Binding<Double> {
        Binding(
            get: { width(of: panel, stored: stored.wrappedValue) },
            set: { stored.wrappedValue = $0 }
        )
    }
}

/// The measured width of a row of panels. Deliberately not observable: a live window resize changes
/// it on every tick, and the view only has to render again when that changes a panel's width.
@MainActor
final class IDEPanelRowMeasure {
    var width = 0.0
    /// The panel widths of the last render.
    var drawn: [IDESidePanelFit.Panel: Double] = [:]
}
