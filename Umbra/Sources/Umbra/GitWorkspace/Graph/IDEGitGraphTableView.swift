import AppKit
import GitIntelligence
import SwiftUI

/// What the history table tells its owner.
struct IDEGitGraphTableActions {
    /// The selection changed: every selected id, and the one the inspector shows (the last one chosen).
    var select: (_ ids: Set<String>, _ primary: String?) -> Void
    /// The rows are within `prefetchDistance` of the end of what is loaded.
    var needsMore: () -> Void
    /// The Log's context menu for the rows `ids`, opened on `clicked`.
    var menu: (_ ids: Set<String>, _ clicked: String) -> NSMenu?
    /// A double-click on a row.
    var open: (_ id: String) -> Void
    /// A ref pill was clicked.
    var revealRef: (_ ref: GitRef) -> Void
    /// Dropping `operand` on `target` means something (the drag may land).
    var canDrop: (_ operand: IDEGitOperand, _ target: IDEGitOperand) -> Bool = { _, _ in false }
    /// The drop happened: preview what it means.
    var drop: (_ operand: IDEGitOperand, _ target: IDEGitOperand) -> Void = { _, _ in }
}

/// The commit list: a fixed-row-height `NSTableView` over `IDEGitHistoryStore.rows`. Only the rows on
/// screen exist as views, and a cell draws itself, so scrolling costs per visible row, not per commit.
struct IDEGitGraphTableView: NSViewRepresentable {
    /// Changes whenever the rows do; the view reloads when it moves.
    let revision: UInt64
    let store: IDEGitHistoryStore
    let selection: Set<String>
    let primary: String?
    let actions: IDEGitGraphTableActions
    /// Moves the list to this row once (compared by value, so the same id again scrolls again).
    var scrollRequest: IDEGitGraphScrollRequest?

    static let prefetchDistance = 100

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let table = IDEGitTableView()
        table.style = .plain
        table.usesAutomaticRowHeights = false
        table.rowHeight = IDEGitGraphMetrics.standard.rowHeight
        table.intercellSpacing = .zero
        table.allowsMultipleSelection = true
        table.allowsColumnReordering = false
        table.allowsColumnResizing = true
        // Only the message column (autoresizing) gives and takes width, so the others stay readable.
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.backgroundColor = .clear
        table.gridStyleMask = []
        table.focusRingType = .none
        table.headerView = NSTableHeaderView()
        table.setAccessibilityLabel("Commit history")

        for column in IDEGitGraphColumn.allCases {
            let tableColumn = NSTableColumn(identifier: column.identifier)
            tableColumn.title = column.title
            tableColumn.minWidth = column.minimumWidth
            tableColumn.width = column.defaultWidth
            tableColumn.resizingMask = column == .message ? [.userResizingMask, .autoresizingMask] : .userResizingMask
            table.addTableColumn(tableColumn)
        }
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.target = context.coordinator
        table.doubleAction = #selector(Coordinator.doubleClicked(_:))
        table.keyHandler = { [weak coordinator = context.coordinator] event, table in
            coordinator?.handleKey(event, in: table) ?? false
        }
        table.menuProvider = { [weak coordinator = context.coordinator] row in
            coordinator?.menu(forRow: row)
        }
        // A commit or a branch label can be dragged onto a branch or a commit: see `IDEGitDropAction`.
        table.registerForDraggedTypes([.string])
        table.setDraggingSourceOperationMask(.generic, forLocal: true)
        context.coordinator.table = table

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.store = store
        coordinator.actions = actions
        coordinator.sync(revision: revision, selection: selection, primary: primary)
        if let request = scrollRequest, request != coordinator.lastScrollRequest {
            coordinator.lastScrollRequest = request
            coordinator.scroll(to: request)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        weak var table: IDEGitTableView?
        var store: IDEGitHistoryStore?
        var actions: IDEGitGraphTableActions?
        var lastScrollRequest: IDEGitGraphScrollRequest?
        private var shownRevision: UInt64?
        private var isApplyingSelection = false
        private var appearanceObserver: IDEAppearanceObserver?
        private var primaryID: String?

        override init() {
            super.init()
            appearanceObserver = IDEAppearanceObserver { [weak self] in
                self?.table?.reloadData()
            }
        }

        // MARK: Syncing with the store

        func sync(revision: UInt64, selection: Set<String>, primary: String?) {
            guard let table, let store else { return }
            primaryID = primary
            if shownRevision != revision {
                shownRevision = revision
                reloadKeepingPlace(table, store: store)
            }
            applySelection(selection, to: table, store: store)
            table.graphColumnWidth(forLanes: store.maximumLaneCount)
        }

        /// Reloads and puts the row that was at the top back at the same offset, so a page loading above
        /// the view (the working-tree row appearing) does not move what is being read.
        private func reloadKeepingPlace(_ table: IDEGitTableView, store: IDEGitHistoryStore) {
            let visible = table.visibleRect
            let topRow = table.rows(in: visible).location
            var anchor: (id: String, offset: CGFloat)?
            if topRow > 0, topRow != NSNotFound, let row = table.cachedIDs.indices.contains(topRow) ? table.cachedIDs[topRow] : nil {
                anchor = (row, table.rect(ofRow: topRow).minY - visible.minY)
            }
            table.cachedIDs = store.rows.map(\.id)
            table.reloadData()
            if let anchor, let moved = store.index(of: anchor.id), moved != topRow {
                let target = table.rect(ofRow: moved).minY - anchor.offset
                table.scroll(NSPoint(x: visible.minX, y: max(0, target)))
            }
        }

        private func applySelection(_ ids: Set<String>, to table: IDEGitTableView, store: IDEGitHistoryStore) {
            let rows = IndexSet(ids.compactMap { store.index(of: $0) })
            guard rows != table.selectedRowIndexes else { return }
            isApplyingSelection = true
            table.selectRowIndexes(rows, byExtendingSelection: false)
            isApplyingSelection = false
        }

        func scroll(to request: IDEGitGraphScrollRequest) {
            guard let table, let store, let row = store.index(of: request.id) else { return }
            table.scrollRowToVisible(row)
            if request.centered {
                let rect = table.rect(ofRow: row)
                let height = table.visibleRect.height
                table.scroll(NSPoint(x: 0, y: max(0, rect.midY - height / 2)))
            }
        }

        // MARK: Data source and delegate

        func numberOfRows(in tableView: NSTableView) -> Int { store?.rows.count ?? 0 }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            let identifier = NSUserInterfaceItemIdentifier("row")
            let view = tableView.makeView(withIdentifier: identifier, owner: nil) as? IDEGitRowView ?? {
                let view = IDEGitRowView()
                view.identifier = identifier
                return view
            }()
            return view
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let store, let tableColumn, let column = IDEGitGraphColumn(identifier: tableColumn.identifier),
                  let item = store.row(at: row) else { return nil }
            if row >= store.rows.count - IDEGitGraphTableView.prefetchDistance, !store.isComplete {
                DispatchQueue.main.async { [weak self] in self?.actions?.needsMore() }
            }
            let cell = tableView.makeView(withIdentifier: column.identifier, owner: nil) as? IDEGitCell ?? {
                let cell = IDEGitCell(column: column)
                cell.identifier = column.identifier
                return cell
            }()
            cell.configure(item, headHash: store.headHash, onRef: { [weak self] ref in self?.actions?.revealRef(ref) })
            return cell
        }

        // MARK: Drag and drop

        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
            guard let commit = store?.row(at: row)?.commit else { return nil }
            let item = NSPasteboardItem()
            item.setString(IDEGitOperand.commit(commit.hash).payload, forType: .string)
            return item
        }

        /// What a drop at `info` would land on: a local branch label under the pointer, else the row's commit.
        private func target(at row: Int, info: NSDraggingInfo) -> IDEGitOperand? {
            guard let table, let commit = store?.row(at: row)?.commit else { return nil }
            if let cell = table.view(atColumn: IDEGitGraphColumn.message.index, row: row, makeIfNecessary: false) as? IDEGitCell,
               let branch = cell.localBranch(atWindowPoint: info.draggingLocation) {
                return .localBranch(branch)
            }
            return .commit(commit.hash)
        }

        private func operand(from info: NSDraggingInfo) -> IDEGitOperand? {
            info.draggingPasteboard.string(forType: .string).flatMap(IDEGitOperand.init(payload:))
        }

        func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int,
                       proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
            guard let operand = operand(from: info), row >= 0, row < (store?.rows.count ?? 0),
                  let target = target(at: row, info: info), actions?.canDrop(operand, target) == true else { return [] }
            tableView.setDropRow(row, dropOperation: .on)
            return .generic
        }

        func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int,
                       dropOperation: NSTableView.DropOperation) -> Bool {
            guard let operand = operand(from: info), let target = target(at: row, info: info),
                  actions?.canDrop(operand, target) == true else { return false }
            actions?.drop(operand, target)
            return true
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !isApplyingSelection, let table, let store else { return }
            let ids = Set(table.selectedRowIndexes.compactMap { store.row(at: $0)?.id })
            // The row the user acted on last is the one the inspector shows.
            let primary = table.selectedRow >= 0 ? store.row(at: table.selectedRow)?.id : nil
            primaryID = primary
            actions?.select(ids, primary)
        }

        @objc func doubleClicked(_ sender: NSTableView) {
            guard sender.clickedRow >= 0, let id = store?.row(at: sender.clickedRow)?.id else { return }
            actions?.open(id)
        }

        // MARK: Menu and keys

        func menu(forRow row: Int) -> NSMenu? {
            guard let table, let store, let item = store.row(at: row), !item.isWorkingTree else { return nil }
            if !table.selectedRowIndexes.contains(row) {
                table.selectRowIndexes([row], byExtendingSelection: false)
            }
            let ids = Set(table.selectedRowIndexes.compactMap { store.row(at: $0)?.id }.filter { $0 != GitGraphLayout.workingTreeHash })
            return actions?.menu(ids, item.id)
        }

        /// Home, End, ⌘↑ (HEAD), `[` and `]` (parent and child). Everything else is the table's own.
        func handleKey(_ event: NSEvent, in table: NSTableView) -> Bool {
            guard let store else { return false }
            let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
            switch event.keyCode {
            case 115 where flags.isEmpty: // Home
                select(row: 0, in: table)
                return true
            case 119 where flags.isEmpty: // End
                select(row: table.numberOfRows - 1, in: table)
                return true
            case 126 where flags == .command: // ⌘↑
                if let head = store.headHash, let row = store.index(of: head) { select(row: row, in: table) }
                return true
            default:
                break
            }
            guard flags.isEmpty, let characters = event.charactersIgnoringModifiers else { return false }
            switch characters {
            case "[": return move(toParent: true, in: table)
            case "]": return move(toParent: false, in: table)
            default: return false
            }
        }

        private func select(row: Int, in table: NSTableView) {
            guard row >= 0, row < table.numberOfRows else { return }
            table.selectRowIndexes([row], byExtendingSelection: false)
            table.scrollRowToVisible(row)
        }

        /// `[` goes to the first parent, `]` to the nearest row below-above that has the selected commit as a parent.
        private func move(toParent: Bool, in table: NSTableView) -> Bool {
            guard let store, table.selectedRow >= 0, let item = store.row(at: table.selectedRow),
                  let commit = item.commit else { return true }
            if toParent {
                guard let parent = commit.parents.first else { return true }
                if let row = store.index(of: parent) {
                    select(row: row, in: table)
                } else {
                    Task { @MainActor in
                        if await store.ensureLoaded(parent), let row = store.index(of: parent) { self.select(row: row, in: table) }
                    }
                }
            } else {
                var row = table.selectedRow - 1
                while row >= 0 {
                    if store.row(at: row)?.commit?.parents.contains(commit.hash) == true {
                        select(row: row, in: table)
                        break
                    }
                    row -= 1
                }
            }
            return true
        }
    }
}

/// A request to move the list to a commit.
struct IDEGitGraphScrollRequest: Equatable {
    let id: String
    var centered = false
    /// Distinguishes two requests for the same commit.
    let token: UInt64
}

// MARK: - Columns

enum IDEGitGraphColumn: CaseIterable {
    case graph, message, author, when, sha

    var identifier: NSUserInterfaceItemIdentifier { NSUserInterfaceItemIdentifier("git.\(self)") }
    init?(identifier: NSUserInterfaceItemIdentifier) {
        guard let match = Self.allCases.first(where: { $0.identifier == identifier }) else { return nil }
        self = match
    }
    /// The column's position: they are added in this order and cannot be reordered.
    var index: Int { Self.allCases.firstIndex(of: self) ?? 0 }

    var title: String {
        switch self {
        case .graph: "Graph"
        case .message: "Message"
        case .author: "Author"
        case .when: "When"
        case .sha: "SHA"
        }
    }
    var minimumWidth: CGFloat {
        switch self {
        case .graph: 40
        case .message: 200
        case .author: 90
        case .when: 70
        case .sha: 64
        }
    }
    var defaultWidth: CGFloat {
        switch self {
        case .graph: IDEGitGraphMetrics.standard.width(forLaneCount: 4)
        case .message: 360
        case .author: 140
        case .when: 80
        case .sha: 68
        }
    }
}

// MARK: - AppKit views

/// A table that hands keys and the right-click to its owner and widens the graph column to the lanes in use.
final class IDEGitTableView: NSTableView {
    var keyHandler: ((NSEvent, NSTableView) -> Bool)?
    var menuProvider: ((Int) -> NSMenu?)?
    /// The ids on screen, for keeping the place across a reload.
    var cachedIDs: [String] = []
    private var lastLaneCount = 0

    override func keyDown(with event: NSEvent) {
        if keyHandler?(event, self) == true { return }
        super.keyDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let row = self.row(at: convert(event.locationInWindow, from: nil))
        guard row >= 0 else { return nil }
        return menuProvider?(row)
    }

    /// The graph column takes the width of the widest row, so a repository with few lanes keeps the message wide.
    func graphColumnWidth(forLanes lanes: Int) {
        guard lanes != lastLaneCount, let column = tableColumns.first else { return }
        lastLaneCount = lanes
        let wanted = IDEGitGraphMetrics.standard.width(forLaneCount: lanes) + 8
        if column.width < wanted { column.width = wanted }
    }

    override var acceptsFirstResponder: Bool { true }
}

/// Draws the selection as one opaque colour (the panel under the theme's selection tint), so the hollow merge
/// nodes, which are filled with the background, match it.
final class IDEGitRowView: NSTableRowView {
    static func background(selected: Bool) -> NSColor {
        let panel = IDEAppearance.NSToken.panel
        guard selected else { return panel }
        let tint = IDEAppearance.NSToken.selection
        return panel.blended(withFraction: tint.alphaComponent, of: tint.withAlphaComponent(1)) ?? panel
    }

    override var isSelected: Bool {
        didSet { if oldValue != isSelected { needsDisplay = true; subviews.forEach { $0.needsDisplay = true } } }
    }

    override func drawBackground(in dirtyRect: NSRect) {
        Self.background(selected: false).setFill()
        dirtyRect.fill()
    }

    override func drawSelection(in dirtyRect: NSRect) {
        Self.background(selected: true).setFill()
        dirtyRect.fill()
    }
}

/// One cell: it draws its column's content for the row it was configured with.
final class IDEGitCell: NSView, NSDraggingSource {
    private let column: IDEGitGraphColumn
    private var row: IDEGitHistoryRow?
    private var headHash: String?
    private var onRef: ((GitRef) -> Void)?
    private var pills: [(rect: CGRect, ref: GitRef)] = []
    /// A press on a pill: a click reveals the ref, a drag carries the branch (see `IDEGitDropAction`).
    private var pressedPill: (rect: CGRect, ref: GitRef)?
    private var pressPoint = CGPoint.zero
    private var isDragging = false

    nonisolated(unsafe) private static let dateFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()

    init(column: IDEGitGraphColumn) {
        self.column = column
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    func configure(_ row: IDEGitHistoryRow, headHash: String?, onRef: @escaping (GitRef) -> Void) {
        self.row = row
        self.headHash = headHash
        self.onRef = onRef
        pills = []
        needsDisplay = true
        toolTip = row.commit.map { "\($0.hash)\n\($0.subject)" }
        setAccessibilityLabel(accessibilitySummary(row))
        setAccessibilityElement(column == .message)
    }

    private func accessibilitySummary(_ row: IDEGitHistoryRow) -> String {
        guard let commit = row.commit else { return "Uncommitted changes, \(row.changeCount) files" }
        return "\(commit.subject), by \(commit.author)"
    }

    private var isSelected: Bool { (superview as? NSTableRowView)?.isSelected ?? false }

    private static let laneColors: [NSColor] = [
        NSColor(srgbRed: 0.25, green: 0.72, blue: 0.55, alpha: 1), NSColor(srgbRed: 0.85, green: 0.65, blue: 0.2, alpha: 1),
        NSColor(srgbRed: 0.4, green: 0.6, blue: 0.95, alpha: 1), NSColor(srgbRed: 0.85, green: 0.4, blue: 0.5, alpha: 1),
        NSColor(srgbRed: 0.65, green: 0.5, blue: 0.9, alpha: 1), NSColor(srgbRed: 0.3, green: 0.75, blue: 0.85, alpha: 1)
    ]
    static func laneColor(_ index: Int) -> NSColor { laneColors[abs(index) % laneColors.count] }

    private var textFont: NSFont { NSFont.systemFont(ofSize: IDEUIFonts.scaledSize(13)) }
    private var smallFont: NSFont { NSFont.systemFont(ofSize: IDEUIFonts.scaledSize(11), weight: .medium) }

    override func draw(_ dirtyRect: NSRect) {
        guard let row, let context = NSGraphicsContext.current?.cgContext else { return }
        switch column {
        case .graph:
            IDEGitGraphRenderer.draw(
                row.graph, in: context, size: bounds.size,
                background: IDEGitRowView.background(selected: isSelected), color: Self.laneColor
            )
        case .message: drawMessage(row)
        case .author: drawAuthor(row)
        case .when: drawText(whenText(row), color: IDEAppearance.NSToken.muted, in: bounds.insetBy(dx: 4, dy: 0))
        case .sha:
            let text = row.commit?.shortHash ?? ""
            let font = NSFont.monospacedSystemFont(ofSize: IDEUIFonts.scaledSize(11), weight: .regular)
            drawText(text, color: IDEAppearance.NSToken.muted, font: font, in: bounds.insetBy(dx: 4, dy: 0))
        }
    }

    private func whenText(_ row: IDEGitHistoryRow) -> String {
        guard let date = row.commit?.date else { return "" }
        return Self.dateFormatter.localizedString(for: date, relativeTo: Date())
    }

    private func drawText(_ text: String, color: NSColor, font: NSFont? = nil, in rect: CGRect) {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let attributed = NSAttributedString(string: text, attributes: [
            .font: font ?? textFont, .foregroundColor: color, .paragraphStyle: style
        ])
        let height = attributed.size().height
        attributed.draw(in: CGRect(x: rect.minX, y: rect.midY - height / 2, width: rect.width, height: height))
    }

    private func drawMessage(_ row: IDEGitHistoryRow) {
        var x: CGFloat = 4
        guard let commit = row.commit else {
            let count = row.changeCount
            let text = count == 1 ? "Uncommitted changes (1 file)" : "Uncommitted changes (\(count) files)"
            let font = NSFontManager.shared.convert(textFont, toHaveTrait: .italicFontMask)
            drawText(text, color: IDEAppearance.NSToken.muted, font: font, in: CGRect(x: x, y: 0, width: bounds.width - x, height: bounds.height))
            return
        }
        let refs = commit.refs.filter { $0.kind != .head || commit.hash == headHash }
        let shown = Array(refs.prefix(4))
        for ref in shown {
            let width = drawPill(ref, at: x)
            x += width + 4
        }
        if refs.count > shown.count {
            let width = drawPill(label: "+\(refs.count - shown.count)", color: IDEAppearance.NSToken.muted, at: x)
            x += width + 4
        }
        drawText(commit.subject, color: IDEAppearance.NSToken.foreground, in: CGRect(x: x + 2, y: 0, width: max(0, bounds.width - x - 6), height: bounds.height))
    }

    private func color(for ref: GitRef) -> NSColor {
        switch ref.kind {
        case .head: IDEAppearance.NSToken.accent
        case .localBranch: NSColor(srgbRed: 0.25, green: 0.72, blue: 0.55, alpha: 1)
        case .remoteBranch: NSColor(srgbRed: 0.4, green: 0.6, blue: 0.95, alpha: 1)
        case .tag: NSColor(srgbRed: 0.85, green: 0.65, blue: 0.2, alpha: 1)
        }
    }

    @discardableResult
    private func drawPill(_ ref: GitRef, at x: CGFloat) -> CGFloat {
        let name = ref.kind == .head ? "HEAD" : ref.name
        let width = drawPill(label: name, color: color(for: ref), at: x)
        pills.append((CGRect(x: x, y: 0, width: width, height: bounds.height), ref))
        return width
    }

    private func drawPill(label: String, color: NSColor, at x: CGFloat) -> CGFloat {
        let attributes: [NSAttributedString.Key: Any] = [.font: smallFont, .foregroundColor: color]
        let size = (label as NSString).size(withAttributes: attributes)
        let maxTextWidth: CGFloat = 140
        let textWidth = min(size.width, maxTextWidth)
        let rect = CGRect(x: x, y: (bounds.height - 18) / 2, width: textWidth + 12, height: 18)
        color.withAlphaComponent(0.16).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 9, yRadius: 9).fill()
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingMiddle
        var drawn = attributes
        drawn[.paragraphStyle] = style
        (label as NSString).draw(
            in: CGRect(x: rect.minX + 6, y: rect.midY - size.height / 2, width: textWidth, height: size.height),
            withAttributes: drawn
        )
        return rect.width
    }

    private func drawAuthor(_ row: IDEGitHistoryRow) {
        guard let commit = row.commit else { return }
        let circle = CGRect(x: 4, y: bounds.midY - 10, width: 20, height: 20)
        let tint = Self.laneColor(abs(commit.author.hashValueStable))
        tint.withAlphaComponent(0.25).setFill()
        NSBezierPath(ovalIn: circle).fill()
        let initials = Self.initials(of: commit.author)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: IDEUIFonts.scaledSize(9), weight: .semibold), .foregroundColor: tint
        ]
        let size = (initials as NSString).size(withAttributes: attributes)
        (initials as NSString).draw(at: CGPoint(x: circle.midX - size.width / 2, y: circle.midY - size.height / 2), withAttributes: attributes)
        drawText(commit.author, color: IDEAppearance.NSToken.foreground, in: CGRect(x: 30, y: 0, width: max(0, bounds.width - 34), height: bounds.height))
    }

    static func initials(of name: String) -> String {
        let words = name.split(whereSeparator: { $0 == " " || $0 == "." || $0 == "-" || $0 == "_" }).prefix(2)
        let letters = words.compactMap(\.first).map { String($0).uppercased() }.joined()
        return letters.isEmpty ? "?" : letters
    }

    /// The local branch whose label is under `point` (window coordinates), for a drop onto a label.
    func localBranch(atWindowPoint point: NSPoint) -> String? {
        guard column == .message else { return nil }
        let local = convert(point, from: nil)
        guard let hit = pills.first(where: { $0.rect.contains(local) }), hit.ref.kind == .localBranch else { return nil }
        return hit.ref.name
    }

    private static func operand(for ref: GitRef) -> IDEGitOperand? {
        switch ref.kind {
        case .localBranch: .localBranch(ref.name)
        case .remoteBranch: .remoteBranch(ref.name)
        case .head, .tag: nil
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        isDragging = false
        if column == .message, let hit = pills.first(where: { $0.rect.contains(point) }) {
            pressedPill = hit
            pressPoint = point
            return
        }
        pressedPill = nil
        super.mouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let pill = pressedPill else {
            super.mouseDragged(with: event)
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        guard !isDragging, hypot(point.x - pressPoint.x, point.y - pressPoint.y) > 4,
              let operand = Self.operand(for: pill.ref) else { return }
        isDragging = true
        let item = NSPasteboardItem()
        item.setString(operand.payload, forType: .string)
        let dragItem = NSDraggingItem(pasteboardWriter: item)
        let frame = pill.rect.insetBy(dx: 0, dy: 3)
        let image = NSImage(size: frame.size, flipped: true) { rect in
            let label = pill.ref.name as NSString
            IDEAppearance.NSToken.card.setFill()
            NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4).fill()
            label.draw(at: CGPoint(x: 6, y: 2), withAttributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: IDEAppearance.NSToken.foreground,
            ])
            return true
        }
        dragItem.setDraggingFrame(frame, contents: image)
        beginDraggingSession(with: [dragItem], event: event, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        defer { pressedPill = nil }
        if let pill = pressedPill, !isDragging {
            onRef?(pill.ref)
            return
        }
        super.mouseUp(with: event)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .generic
    }
}

private extension String {
    /// A hash that does not change between launches, so an author keeps their colour.
    var hashValueStable: Int {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
        return Int(truncatingIfNeeded: hash & 0x7fff_ffff)
    }
}
