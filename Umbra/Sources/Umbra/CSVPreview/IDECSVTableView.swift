import AppKit
import Penumbra

// swiftlint:disable file_length

/// Laid over the editor while a CSV or TSV file's table preview is showing. Read-only: a
/// virtualized `NSTableView` over an `IDECSVTable`, with row numbers, header-click column
/// selection, context-menu/button sorting, and column or row copying.
@MainActor
final class IDECSVTableView: NSView {
    private static let searchPlaceholder = "Search rows"
// swiftlint:disable:previous type_body_length
    /// A double-click on a row: the zero-based line of the buffer the row starts on.
    var onRevealLine: ((Int) -> Void)?

    private let topBar = NSStackView()
    private let scrollView = NSScrollView()
    private let tableView = IDECSVNSTableView()
    private let searchField = NSSearchField()
    private let copyColumnButton = NSButton(title: "Copy Column", target: nil, action: nil)
    private let sortButton = NSPopUpButton(frame: .zero, pullsDown: true)
    private let headerMenu = NSMenu(title: "Column")
    private let tableMenu = NSMenu(title: "CSV Table")
    private let footer = NSTextField(labelWithString: "")
    private let message = NSTextField(labelWithString: "")
    private var table = IDECSVTable.empty
    /// Row indexes into `table.rows` in display order.
    private var order: [Int] = []
    private var sortKey: String?
    private var sortAscending = true
    // swiftlint:disable:next discouraged_optional_boolean
    private var numericColumns: [Bool?] = []
    private var configuredHeader: [String] = []
    private var footerHeight: NSLayoutConstraint?
    /// What the search field holds; rows with no cell containing it are hidden.
    private var query = ""
    private var searchTask: Task<Void, Never>?
    /// Generation of the latest filter/sort request; stale detached results are dropped.
    private var sortGeneration = 0
    /// Selected data column indices (view-based `NSTableView` does not support built-in column selection).
    private var selectedColumns = IndexSet()
    /// Most recently clicked data column for ⇧-click range extension.
    private var columnSelectionAnchor: Int?
    /// Target column/row captured when a context menu opens.
    private var contextMenuColumn: Int?
    private var contextMenuRow = -1

    private static let rowNumberID = NSUserInterfaceItemIdentifier("csv.row")

    /// Recolours the open table when the UI colour scheme or font changes.
    private var appearanceObserver: IDEAppearanceObserver?

    // swiftlint:disable:next function_body_length
    override init(frame: CGRect) {
        super.init(frame: frame)
        wantsLayer = true
        isHidden = true

        tableView.style = .plain
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.allowsMultipleSelection = true
        tableView.allowsColumnSelection = false
        tableView.allowsEmptySelection = true
        tableView.allowsColumnReordering = false
        tableView.allowsColumnResizing = true
        tableView.columnAutoresizingStyle = .noColumnAutoresizing
        tableView.gridStyleMask = [.solidVerticalGridLineMask]
        tableView.backgroundColor = .clear
        tableView.headerView = NSTableHeaderView()
        tableView.delegate = self
        tableView.dataSource = self
        tableView.target = self
        tableView.doubleAction = #selector(rowDoubleClicked)
        tableView.copyHandler = { [weak self] in self?.copySelection() }
        tableView.hasColumnSelection = { [weak self] in self?.selectedColumns.isEmpty == false }
        tableView.onBodyClick = { [weak self] row in self?.handleTableBodyClick(row: row) }
        tableView.onSelectAll = { [weak self] in self?.handleSelectAllRows() }
        tableView.onClearSelection = { [weak self] in self?.clearAllSelection() }

        headerMenu.delegate = self
        tableMenu.delegate = self
        tableView.headerView?.menu = headerMenu
        tableView.menu = tableMenu

        searchField.placeholderString = Self.searchPlaceholder
        searchField.sendsSearchStringImmediately = true
        searchField.delegate = self
        // The overlay draws its own editor fill: the field stays transparent so it never renders
        // a system fill that disagrees with the selected UI theme.
        searchField.isBordered = false
        searchField.isBezeled = false
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        searchField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        searchField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        copyColumnButton.bezelStyle = .accessoryBarAction
        copyColumnButton.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: "Copy Column")
        copyColumnButton.imagePosition = .imageLeading
        copyColumnButton.target = self
        copyColumnButton.action = #selector(copySelectedColumnsAction)
        copyColumnButton.isHidden = true
        copyColumnButton.setContentHuggingPriority(.required, for: .horizontal)
        copyColumnButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        sortButton.bezelStyle = .accessoryBarAction
        sortButton.autoenablesItems = false
        sortButton.isEnabled = false
        sortButton.menu?.delegate = self
        sortButton.setContentHuggingPriority(.required, for: .horizontal)
        sortButton.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        updateSortButtonTitle()

        topBar.orientation = .horizontal
        topBar.alignment = .centerY
        topBar.spacing = 8
        topBar.detachesHiddenViews = true
        topBar.translatesAutoresizingMaskIntoConstraints = false
        topBar.addArrangedSubview(searchField)
        topBar.addArrangedSubview(copyColumnButton)
        topBar.addArrangedSubview(sortButton)
        addSubview(topBar)

        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.drawsBackground = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scrollView)

        footer.alignment = .center
        footer.font = .systemFont(ofSize: 11)
        footer.translatesAutoresizingMaskIntoConstraints = false
        addSubview(footer)

        message.alignment = .center
        message.font = .systemFont(ofSize: 13)
        message.translatesAutoresizingMaskIntoConstraints = false
        addSubview(message)

        let footerHeight = footer.heightAnchor.constraint(equalToConstant: 0)
        self.footerHeight = footerHeight
        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            topBar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            topBar.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            sortButton.widthAnchor.constraint(lessThanOrEqualToConstant: 220),
            scrollView.topAnchor.constraint(equalTo: topBar.bottomAnchor, constant: 8),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: footer.topAnchor),
            footer.leadingAnchor.constraint(equalTo: leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: bottomAnchor),
            footerHeight,
            message.centerXAnchor.constraint(equalTo: centerXAnchor),
            message.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
        applyColors()
        appearanceObserver = IDEAppearanceObserver { [weak self] in
            guard let self else {
                return
            }
            applyColors()
            tableView.reloadData()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Rebuilt on every show so a changed UI color scheme or font is picked up.
    func show() {
        isHidden = false
        applyColors()
        tableView.reloadData()
    }

    func hide() {
        isHidden = true
    }

    func focus() {
        window?.makeFirstResponder(tableView)
    }

    /// ⌘F: the search field takes the keyboard, with its text selected.
    func focusSearch() {
        window?.makeFirstResponder(searchField)
        searchField.selectText(nil)
    }

    /// Shows `table`, keeping the scroll position, selection and sort when the columns are the same.
    func update(_ table: IDECSVTable) {
        let sameColumns = table.header == configuredHeader
        self.table = table
        numericColumns = Array(repeating: nil, count: table.columnCount)
        if !sameColumns { rebuildColumns() }
        if let sortKey, columnIndex(of: sortKey) == nil {
            self.sortKey = nil
        }
        selectedColumns = selectedColumns.filteredIndexSet { $0 < table.columnCount }
        if let anchor = columnSelectionAnchor, anchor >= table.columnCount {
            columnSelectionAnchor = nil
        }
        order.removeAll { $0 >= table.rows.count }
        updateSortControls()
        if !query.isEmpty || sortKey != nil {
            tableView.reloadData()
        }
        applySort()
        updateHeaderSelection()
        updateSelectionUI()
        updateFooter()
        message.stringValue = table.columnCount == 0 ? "Empty file" : ""
        message.isHidden = table.columnCount != 0
    }

    // MARK: - Selection & Sorting API

    /// Data column indices currently selected (excluding the `#` row-number column).
    var selectedColumnIndices: [Int] { Array(selectedColumns) }

    var footerText: String { footer.stringValue }
    var isCopyColumnButtonHidden: Bool { copyColumnButton.isHidden }
    var sortButtonTitle: String { sortButton.itemTitle(at: 0) }
    var displayRowOrder: [Int] { order }

    /// Selects a data column (clearing row selection) and focuses the table for ⌘C.
    func selectColumn(_ dataIndex: Int, extending: Bool = false) {
        guard dataIndex >= 0, dataIndex < table.columnCount else {
            return
        }
        if !tableView.selectedRowIndexes.isEmpty {
            tableView.selectRowIndexes(IndexSet(), byExtendingSelection: false)
        }
        if extending {
            selectedColumns.insert(dataIndex)
        } else {
            selectedColumns = IndexSet(integer: dataIndex)
        }
        columnSelectionAnchor = dataIndex
        focus()
        selectionChanged()
    }

    /// Applies header-click selection semantics: click selects one column, ⌘-click toggles,
    /// ⇧-click selects a contiguous range, and clicking `#` (`nil`) clears column selection.
    func handleHeaderClick(column dataIndex: Int?, modifiers: NSEvent.ModifierFlags = []) {
        guard let dataIndex, dataIndex >= 0, dataIndex < table.columnCount else {
            clearColumnSelection()
            return
        }
        if !tableView.selectedRowIndexes.isEmpty {
            tableView.selectRowIndexes(IndexSet(), byExtendingSelection: false)
        }
        if modifiers.contains(.shift), let anchor = columnSelectionAnchor {
            selectedColumns = IndexSet(integersIn: min(anchor, dataIndex)...max(anchor, dataIndex))
        } else if modifiers.contains(.command) {
            if selectedColumns.contains(dataIndex) {
                selectedColumns.remove(dataIndex)
            } else {
                selectedColumns.insert(dataIndex)
                columnSelectionAnchor = dataIndex
            }
        } else {
            selectedColumns = IndexSet(integer: dataIndex)
            columnSelectionAnchor = dataIndex
        }
        focus()
        selectionChanged()
    }

    /// Sorts by `dataIndex`, or clears sorting when `nil`.
    func sort(byColumn dataIndex: Int?, ascending: Bool = true) {
        if let dataIndex, dataIndex >= 0, dataIndex < table.columnCount {
            sortKey = Self.columnID(dataIndex).rawValue
            sortAscending = ascending
        } else {
            sortKey = nil
            sortAscending = true
        }
        updateSortControls()
        applySort()
    }

    /// Formats the current selection (selected columns, else selected rows, else all visible rows).
    func copyTextForCurrentSelection(includeHeader: Bool = false) -> String {
        let selected = selectedColumnIndices
        if !selected.isEmpty {
            return table.formattedCopy(rowOrder: order, columns: selected, includeHeader: includeHeader)
        }
        let selectedRows = tableView.selectedRowIndexes
        let displayRows = selectedRows.isEmpty ? Array(order.indices) : Array(selectedRows)
        let sourceRows = displayRows.compactMap { $0 < order.count ? order[$0] : nil }
        return table.formattedCopy(rowOrder: sourceRows, columns: nil, includeHeader: includeHeader)
    }

    /// Formats every currently visible value in one data column.
    func copyText(forColumn dataIndex: Int, includeHeader: Bool = false) -> String {
        table.formattedCopy(rowOrder: order, columns: [dataIndex], includeHeader: includeHeader)
    }

    // MARK: - Columns

    private func rebuildColumns() {
        selectedColumns.removeAll()
        columnSelectionAnchor = nil
        tableView.deselectAll(nil)
        for column in tableView.tableColumns { tableView.removeTableColumn(column) }
        configuredHeader = table.header
        guard table.columnCount > 0 else {
            return
        }

        let font = IDEEditorTheme.shared.current.font
        let rowNumbers = NSTableColumn(identifier: Self.rowNumberID)
        rowNumbers.title = "#"
        rowNumbers.headerToolTip = "Row number"
        rowNumbers.width = 56
        rowNumbers.minWidth = 40
        rowNumbers.resizingMask = .userResizingMask
        tableView.addTableColumn(rowNumbers)

        for index in 0..<table.columnCount {
            let column = NSTableColumn(identifier: Self.columnID(index))
            let title = table.columnTitle(at: index)
            column.headerCell = IDECSVHeaderCell(textCell: title)
            column.title = title
            column.headerToolTip = "Click to select column · Right-click to sort or copy"
            column.minWidth = 40
            column.width = Self.initialWidth(for: index, in: table, font: font)
            column.resizingMask = .userResizingMask
            tableView.addTableColumn(column)
        }
    }

    private static func columnID(_ index: Int) -> NSUserInterfaceItemIdentifier {
        NSUserInterfaceItemIdentifier("csv.col.\(index)")
    }

    private func columnIndex(of key: String) -> Int? {
        guard key.hasPrefix("csv.col."), let index = Int(key.dropFirst("csv.col.".count)),
              index >= 0, index < table.columnCount else { return nil }
        return index
    }

    private func dataColumnIndex(atTableColumn tableIndex: Int) -> Int? {
        guard tableIndex >= 0, tableIndex < tableView.tableColumns.count else {
            return nil
        }
        return columnIndex(of: tableView.tableColumns[tableIndex].identifier.rawValue)
    }

    private func truncatedTitle(_ title: String, limit: Int = 24) -> String {
        guard title.count > limit else {
            return title
        }
        return String(title.prefix(limit - 1)) + "…"
    }

    /// Wide enough for the header and the first rows' values, within a readable range.
    private static func initialWidth(for column: Int, in table: IDECSVTable, font: NSFont) -> CGFloat {
        let attributes: [NSAttributedString.Key: Any] = [.font: font]
        var widest = (table.header[column] as NSString).size(withAttributes: attributes).width + 24
        for row in table.rows.prefix(50) {
            widest = max(widest, (row[column] as NSString).size(withAttributes: attributes).width + 16)
        }
        return min(max(widest, 60), 360)
    }

    // MARK: - Sorting & Footer

    private func updateSortControls() {
        sortButton.isEnabled = table.columnCount > 0
        updateSortButtonTitle()
        updateSortIndicators()
    }

    private func updateSortButtonTitle() {
        let title: String
        let symbolName: String
        if let sortKey, let column = columnIndex(of: sortKey) {
            title = "Sort: \(truncatedTitle(table.columnTitle(at: column), limit: 18))"
            symbolName = sortAscending ? "arrow.up" : "arrow.down"
        } else {
            title = "Sort"
            symbolName = "arrow.up.arrow.down"
        }
        let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: title)
        if sortButton.numberOfItems == 0 {
            sortButton.addItem(withTitle: title)
        }
        if let item = sortButton.item(at: 0) {
            item.title = title
            item.image = image
        }
    }

    private func updateSortIndicators() {
        let ascending = NSImage(named: "NSAscendingSortIndicator")
            ?? NSImage(systemSymbolName: "chevron.up", accessibilityDescription: "Sorted ascending")
        let descending = NSImage(named: "NSDescendingSortIndicator")
            ?? NSImage(systemSymbolName: "chevron.down", accessibilityDescription: "Sorted descending")
        for column in tableView.tableColumns {
            if let sortKey, column.identifier.rawValue == sortKey {
                tableView.setIndicatorImage(sortAscending ? ascending : descending, in: column)
            } else {
                tableView.setIndicatorImage(nil, in: column)
            }
        }
    }

    private func updateHeaderSelection() {
        for column in tableView.tableColumns {
            guard let headerCell = column.headerCell as? IDECSVHeaderCell else { continue }
            if let index = columnIndex(of: column.identifier.rawValue) {
                headerCell.isSelected = selectedColumns.contains(index)
            } else {
                headerCell.isSelected = false
            }
        }
        tableView.headerView?.needsDisplay = true
    }

    private func updateSelectionUI() {
        let count = selectedColumns.count
        copyColumnButton.isHidden = count == 0
        if count == 1 {
            copyColumnButton.title = "Copy Column"
            copyColumnButton.toolTip = "Copy all values in the selected column (⌘C)"
        } else if count > 1 {
            copyColumnButton.title = "Copy \(count) Columns"
            copyColumnButton.toolTip = "Copy all values in the selected columns (⌘C)"
        }
    }

    private func updateFooter() {
        var parts: [String] = []
        if !query.isEmpty {
            parts.append("\(order.count.formatted()) of \(table.rows.count.formatted()) rows match")
        }
        let selected = selectedColumnIndices
        if !selected.isEmpty {
            let label = selected.count == 1
                ? "Column \"\(truncatedTitle(table.columnTitle(at: selected[0])))\" selected"
                : "\(selected.count) columns selected"
            let valueCount = order.count * selected.count
            parts.append("\(label) · \(valueCount.formatted()) \(valueCount == 1 ? "value" : "values")")
        }
        if table.isTruncated {
            parts.append("Showing the first \(IDECSVTable.maximumRows.formatted()) rows")
        }
        footer.stringValue = parts.joined(separator: " · ")
        footerHeight?.constant = parts.isEmpty ? 0 : 22
    }

    /// Filters by the search text, then sorts by the chosen column. The scan and sort run in a
    /// detached task (a 200k-row filter is not main-actor work); only the resulting order is
    /// published, and a superseded generation is dropped.
    private func applySort() {
        sortGeneration += 1
        let generation = sortGeneration
        let rows = table.rows
        let query = query
        let column = sortKey.flatMap { columnIndex(of: $0) }
        let ascending = sortAscending

        if query.isEmpty && column == nil {
            order = Array(rows.indices)
            tableView.reloadData()
            updateFooter()
            return
        }

        Task.detached(priority: .userInitiated) {
            var indexes = rows.indices.filter { row in
                query.isEmpty || rows[row].contains { $0.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
            }
            // swiftlint:disable:next discouraged_optional_boolean
            var numeric: Bool?
            if let column {
                var sawValue = false
                var isNum = true
                for row in rows {
                    let value = row[column].trimmingCharacters(in: .whitespaces)
                    if value.isEmpty { continue }
                    sawValue = true
                    if Double(value) == nil { isNum = false; break }
                }
                numeric = sawValue && isNum
                if numeric == true {
                    let values = rows.map { Double($0[column].trimmingCharacters(in: .whitespaces)) ?? -.infinity }
                    indexes.sort { lhs, rhs in
                        values[lhs] == values[rhs] ? lhs < rhs : (values[lhs] < values[rhs]) == ascending
                    }
                } else {
                    indexes.sort { lhs, rhs in
                        let result = rows[lhs][column].localizedStandardCompare(rows[rhs][column])
                        return result == .orderedSame ? lhs < rhs : (result == .orderedAscending) == ascending
                    }
                }
            }
            await MainActor.run { [weak self] in
                guard let self, generation == sortGeneration else {
                    return
                }
                if let column, let numeric { numericColumns[column] = numeric }
                order = indexes
                tableView.reloadData()
                updateFooter()
            }
        }
    }

    /// True when every non-empty value in the column reads as a number.
    private func isNumeric(_ column: Int) -> Bool {
        if let cached = numericColumns[column] {
            return cached
        }
        var sawValue = false
        var numeric = true
        for row in table.rows {
            let value = row[column].trimmingCharacters(in: .whitespaces)
            if value.isEmpty { continue }
            sawValue = true
            if Double(value) == nil {
                numeric = false
                break
            }
        }
        let result = sawValue && numeric
        numericColumns[column] = result
        return result
    }

    // MARK: - Selection Helpers

    private func selectionChanged() {
        updateHeaderSelection()
        updateSelectionUI()
        updateFooter()
        redrawVisibleCells()
    }

    private func clearColumnSelection() {
        guard !selectedColumns.isEmpty || columnSelectionAnchor != nil else {
            return
        }
        selectedColumns.removeAll()
        columnSelectionAnchor = nil
        selectionChanged()
    }

    private func handleTableBodyClick(row: Int) {
        if !selectedColumns.isEmpty {
            clearColumnSelection()
        }
        if row < 0 {
            tableView.deselectAll(nil)
            selectionChanged()
        }
    }

    private func handleSelectAllRows() {
        clearColumnSelection()
    }

    private func clearAllSelection() {
        selectedColumns.removeAll()
        columnSelectionAnchor = nil
        tableView.deselectAll(nil)
        selectionChanged()
    }

    private func redrawVisibleCells() {
        let visible = tableView.rows(in: tableView.visibleRect)
        guard visible.location != NSNotFound, visible.length > 0 else {
            return
        }
        let upper = min(NSMaxRange(visible), order.count)
        guard visible.location < upper else {
            return
        }
        tableView.reloadData(
            forRowIndexes: IndexSet(integersIn: visible.location..<upper),
            columnIndexes: tableView.columnIndexes(in: tableView.visibleRect)
        )
    }

    // MARK: - Actions

    @objc private func rowDoubleClicked() {
        let row = tableView.clickedRow
        guard row >= 0, row < order.count else {
            return
        }
        let source = order[row]
        guard source < table.sourceLines.count else {
            return
        }
        onRevealLine?(table.sourceLines[source])
    }

    /// Copies the selected column(s), else the selected rows (or all rows when none is selected).
    private func copySelection() {
        writeToPasteboard(copyTextForCurrentSelection())
    }

    @objc private func copySelectedColumnsAction() {
        let selected = selectedColumnIndices
        guard !selected.isEmpty else {
            return
        }
        writeToPasteboard(table.formattedCopy(rowOrder: order, columns: selected, includeHeader: false))
    }

    @objc private func copySelectedColumnsWithHeaderAction() {
        let selected = selectedColumnIndices
        guard !selected.isEmpty else {
            return
        }
        writeToPasteboard(table.formattedCopy(rowOrder: order, columns: selected, includeHeader: true))
    }

    @objc private func selectContextColumn() {
        guard let column = contextMenuColumn else {
            return
        }
        selectColumn(column)
    }

    @objc private func copyContextColumn() {
        guard let column = contextMenuColumn else {
            return
        }
        writeToPasteboard(copyText(forColumn: column, includeHeader: false))
    }

    @objc private func copyContextColumnWithHeader() {
        guard let column = contextMenuColumn else {
            return
        }
        writeToPasteboard(copyText(forColumn: column, includeHeader: true))
    }

    @objc private func copyContextCell() {
        guard let column = contextMenuColumn, contextMenuRow >= 0, contextMenuRow < order.count else {
            return
        }
        let source = order[contextMenuRow]
        guard source < table.rows.count, column < table.rows[source].count else {
            return
        }
        writeToPasteboard(table.rows[source][column])
    }

    @objc private func copyContextRows() {
        let selectedRows = tableView.selectedRowIndexes
        let displayRows: [Int]
        if !selectedRows.isEmpty {
            displayRows = Array(selectedRows)
        } else if contextMenuRow >= 0, contextMenuRow < order.count {
            displayRows = [contextMenuRow]
        } else {
            return
        }
        let sourceRows = displayRows.compactMap { $0 < order.count ? order[$0] : nil }
        writeToPasteboard(table.formattedCopy(rowOrder: sourceRows, columns: nil, includeHeader: false))
    }

    @objc private func revealContextRow() {
        guard contextMenuRow >= 0, contextMenuRow < order.count else {
            return
        }
        let source = order[contextMenuRow]
        guard source < table.sourceLines.count else {
            return
        }
        onRevealLine?(table.sourceLines[source])
    }

    @objc private func sortContextColumnAscending() {
        guard let column = contextMenuColumn else {
            return
        }
        sort(byColumn: column, ascending: true)
    }

    @objc private func sortContextColumnDescending() {
        guard let column = contextMenuColumn else {
            return
        }
        sort(byColumn: column, ascending: false)
    }

    @objc private func sortByColumnFromMenu(_ item: NSMenuItem) {
        let column = item.tag
        guard column >= 0, column < table.columnCount else {
            return
        }
        let targetKey = Self.columnID(column).rawValue
        let ascending = sortKey == targetKey ? !sortAscending : true
        sort(byColumn: column, ascending: ascending)
    }

    @objc private func sortCurrentAscending() {
        guard let sortKey, let column = columnIndex(of: sortKey) else {
            return
        }
        sort(byColumn: column, ascending: true)
    }

    @objc private func sortCurrentDescending() {
        guard let sortKey, let column = columnIndex(of: sortKey) else {
            return
        }
        sort(byColumn: column, ascending: false)
    }

    @objc private func clearSortFromMenu() {
        sort(byColumn: nil)
    }

    @objc private func clearSelectionFromMenu() {
        clearAllSelection()
    }

    private func writeToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func applyColors() {
        layer?.backgroundColor = IDEAppearance.NSToken.editor.cgColor
        footer.textColor = IDEAppearance.NSToken.muted
        message.textColor = IDEAppearance.NSToken.muted
        tableView.gridColor = IDEAppearance.NSToken.border
        tableView.headerView?.needsDisplay = true
        searchField.textColor = IDEAppearance.NSToken.foreground
        searchField.placeholderAttributedString = NSAttributedString(
            string: Self.searchPlaceholder,
            attributes: [
                .foregroundColor: IDEAppearance.NSToken.muted,
                .font: searchField.font ?? .systemFont(ofSize: NSFont.smallSystemFontSize)
            ]
        )
    }
}

// MARK: - Table

extension IDECSVTableView: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int { order.count }

    func tableView(_ tableView: NSTableView, didClick tableColumn: NSTableColumn) {
        let modifiers = NSApp.currentEvent?.modifierFlags ?? []
        let column = tableColumn.identifier == Self.rowNumberID ? nil : columnIndex(of: tableColumn.identifier.rawValue)
        handleHeaderClick(column: column, modifiers: modifiers)
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        if !tableView.selectedRowIndexes.isEmpty, !selectedColumns.isEmpty {
            selectedColumns.removeAll()
            columnSelectionAnchor = nil
        }
        selectionChanged()
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumn, row < order.count else {
            return nil
        }
        let identifier = tableColumn.identifier
        let cell: NSTextField
        if let reused = tableView.makeView(withIdentifier: identifier, owner: self) as? NSTextField {
            cell = reused
        } else {
            cell = NSTextField(labelWithString: "")
            cell.identifier = identifier
            cell.lineBreakMode = .byTruncatingTail
            cell.usesSingleLineMode = true
        }
        let source = order[row]
        let dataColumn = columnIndex(of: identifier.rawValue)
        let isColumnSelected = dataColumn.map { selectedColumns.contains($0) } ?? false

        cell.font = IDEEditorTheme.shared.current.font
        if isColumnSelected {
            cell.drawsBackground = true
            cell.backgroundColor = IDEAppearance.NSToken.selection
        } else {
            cell.drawsBackground = false
            cell.backgroundColor = .clear
        }

        if identifier == Self.rowNumberID {
            cell.stringValue = String(source + 1)
            cell.alignment = .right
            cell.textColor = IDEAppearance.NSToken.muted
        } else if let column = dataColumn,
                  source < table.rows.count, column < table.rows[source].count {
            cell.stringValue = table.rows[source][column]
            cell.alignment = isNumeric(column) ? .right : .left
            cell.textColor = IDEAppearance.NSToken.foreground
            highlightMatches(in: cell, inSelectedColumn: isColumnSelected)
        } else {
            cell.stringValue = ""
        }
        return cell
    }

    /// Marks every occurrence of the search text in a cell's (already set) string.
    private func highlightMatches(in cell: NSTextField, inSelectedColumn: Bool) {
        guard !query.isEmpty else {
            return
        }
        let text = cell.stringValue
        let marked = NSMutableAttributedString(string: text, attributes: [
            .font: cell.font as Any,
            .foregroundColor: cell.textColor as Any
        ])
        let highlightColor = inSelectedColumn
            ? IDEAppearance.NSToken.accent.withAlphaComponent(0.35)
            : IDEAppearance.NSToken.selection
        var searchRange = text.startIndex..<text.endIndex
        while let found = text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive], range: searchRange) {
            marked.addAttribute(
                .backgroundColor,
                value: highlightColor,
                range: NSRange(found, in: text)
            )
            searchRange = found.upperBound..<text.endIndex
        }
        cell.attributedStringValue = marked
    }
}

// MARK: - Menus

extension IDECSVTableView: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === sortButton.menu {
            populateSortMenu(menu)
        } else if menu === headerMenu {
            populateHeaderMenu(menu)
        } else if menu === tableMenu {
            populateTableMenu(menu)
        }
    }

    private func makeMenuItem(
        _ title: String,
        action: Selector,
        state: NSControl.StateValue = .off,
        tag: Int = 0
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.state = state
        item.tag = tag
        return item
    }

    private func populateSortMenu(_ menu: NSMenu) {
        while menu.numberOfItems > 1 {
            menu.removeItem(at: 1)
        }
        updateSortButtonTitle()

        menu.addItem(makeMenuItem(
            "Original Order",
            action: #selector(clearSortFromMenu),
            state: sortKey == nil ? .on : .off
        ))
        if sortKey != nil {
            menu.addItem(makeMenuItem(
                "Ascending",
                action: #selector(sortCurrentAscending),
                state: sortAscending ? .on : .off
            ))
            menu.addItem(makeMenuItem(
                "Descending",
                action: #selector(sortCurrentDescending),
                state: sortAscending ? .off : .on
            ))
        }
        guard table.columnCount > 0 else {
            return
        }
        menu.addItem(.separator())
        for index in 0..<table.columnCount {
            let isActive = sortKey == Self.columnID(index).rawValue
            menu.addItem(makeMenuItem(
                table.columnTitle(at: index),
                action: #selector(sortByColumnFromMenu(_:)),
                state: isActive ? .on : .off,
                tag: index
            ))
        }
    }

    private func headerClickedDataColumn() -> Int? {
        let tableCol: Int
        if let headerView = tableView.headerView, let window = headerView.window {
            let point = headerView.convert(window.mouseLocationOutsideOfEventStream, from: nil)
            tableCol = headerView.column(at: point)
        } else {
            tableCol = tableView.clickedColumn
        }
        return dataColumnIndex(atTableColumn: tableCol)
    }

    private func populateHeaderMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        contextMenuColumn = headerClickedDataColumn()
        contextMenuRow = -1

        if let column = contextMenuColumn {
            let title = truncatedTitle(table.columnTitle(at: column))
            let isSortedHere = sortKey == Self.columnID(column).rawValue
            menu.addItem(makeMenuItem("Select Column \"\(title)\"", action: #selector(selectContextColumn)))
            menu.addItem(makeMenuItem("Copy Column \"\(title)\"", action: #selector(copyContextColumn)))
            menu.addItem(makeMenuItem("Copy Column \"\(title)\" with Header", action: #selector(copyContextColumnWithHeader)))
            menu.addItem(.separator())
            menu.addItem(makeMenuItem(
                "Sort \"\(title)\" Ascending",
                action: #selector(sortContextColumnAscending),
                state: isSortedHere && sortAscending ? .on : .off
            ))
            menu.addItem(makeMenuItem(
                "Sort \"\(title)\" Descending",
                action: #selector(sortContextColumnDescending),
                state: isSortedHere && !sortAscending ? .on : .off
            ))
            if sortKey != nil {
                menu.addItem(makeMenuItem("Clear Sort", action: #selector(clearSortFromMenu)))
            }
        } else {
            if !selectedColumns.isEmpty || !tableView.selectedRowIndexes.isEmpty {
                menu.addItem(makeMenuItem("Clear Selection", action: #selector(clearSelectionFromMenu)))
            }
            if sortKey != nil {
                menu.addItem(makeMenuItem("Clear Sort", action: #selector(clearSortFromMenu)))
            }
        }
    }

    private func populateTableMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        contextMenuRow = tableView.clickedRow
        contextMenuColumn = dataColumnIndex(atTableColumn: tableView.clickedColumn)

        let selected = selectedColumnIndices
        if selected.count > 1 {
            menu.addItem(makeMenuItem(
                "Copy \(selected.count) Selected Columns",
                action: #selector(copySelectedColumnsAction)
            ))
            menu.addItem(makeMenuItem(
                "Copy \(selected.count) Selected Columns with Headers",
                action: #selector(copySelectedColumnsWithHeaderAction)
            ))
            menu.addItem(.separator())
        }

        if let column = contextMenuColumn {
            let title = truncatedTitle(table.columnTitle(at: column))
            if contextMenuRow >= 0, contextMenuRow < order.count {
                menu.addItem(makeMenuItem("Copy Cell", action: #selector(copyContextCell)))
            }
            menu.addItem(makeMenuItem("Copy Column \"\(title)\"", action: #selector(copyContextColumn)))
            menu.addItem(makeMenuItem("Copy Column \"\(title)\" with Header", action: #selector(copyContextColumnWithHeader)))
            menu.addItem(makeMenuItem("Select Column \"\(title)\"", action: #selector(selectContextColumn)))
        }

        if !tableView.selectedRowIndexes.isEmpty {
            let count = tableView.selectedRowIndexes.count
            let label = count == 1 ? "Copy Selected Row" : "Copy \(count) Selected Rows"
            menu.addItem(makeMenuItem(label, action: #selector(copyContextRows)))
        } else if contextMenuRow >= 0, contextMenuRow < order.count {
            menu.addItem(makeMenuItem("Copy Row", action: #selector(copyContextRows)))
        }

        if let column = contextMenuColumn {
            appendSortItems(menu, column: column)
        }

        if contextMenuRow >= 0, contextMenuRow < order.count {
            menu.addItem(.separator())
            menu.addItem(makeMenuItem("Reveal Row in Source", action: #selector(revealContextRow)))
        }
    }

    private func appendSortItems(_ menu: NSMenu, column: Int) {
        let title = truncatedTitle(table.columnTitle(at: column))
        let isSortedHere = sortKey == Self.columnID(column).rawValue
        menu.addItem(.separator())
        menu.addItem(makeMenuItem(
            "Sort \"\(title)\" Ascending",
            action: #selector(sortContextColumnAscending),
            state: isSortedHere && sortAscending ? .on : .off
        ))
        menu.addItem(makeMenuItem(
            "Sort \"\(title)\" Descending",
            action: #selector(sortContextColumnDescending),
            state: isSortedHere && !sortAscending ? .on : .off
        ))
        if sortKey != nil {
            menu.addItem(makeMenuItem("Clear Sort", action: #selector(clearSortFromMenu)))
        }
    }
}

/// Header cell that highlights selected columns without relying on cell-based `allowsColumnSelection`.
private final class IDECSVHeaderCell: NSTableHeaderCell {
    var isSelected = false

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView) {
        super.draw(withFrame: cellFrame, in: controlView)
        guard isSelected else {
            return
        }
        IDEAppearance.NSToken.accent.withAlphaComponent(0.16).setFill()
        cellFrame.fill(using: .sourceOver)
        IDEAppearance.NSToken.accent.setFill()
        let bar = NSRect(x: cellFrame.minX, y: cellFrame.maxY - 2, width: cellFrame.width, height: 2)
        bar.fill()
    }
}

/// An `NSTableView` that answers ⌘C itself, switches cleanly between column and row selection,
/// and lets Esc clear selection.
private final class IDECSVNSTableView: NSTableView {
    var copyHandler: (() -> Void)?
    var hasColumnSelection: (() -> Bool)?
    var onBodyClick: ((Int) -> Void)?
    var onSelectAll: (() -> Void)?
    var onClearSelection: (() -> Void)?

    @objc func copy(_ sender: Any?) {
        copyHandler?()
    }

    override func mouseDown(with event: NSEvent) {
        if !event.modifierFlags.contains(.control) {
            let point = convert(event.locationInWindow, from: nil)
            onBodyClick?(row(at: point))
        }
        super.mouseDown(with: event)
    }

    override func selectAll(_ sender: Any?) {
        onSelectAll?()
        super.selectAll(sender)
    }

    override func cancelOperation(_ sender: Any?) {
        if hasColumnSelection?() == true || !selectedRowIndexes.isEmpty {
            onClearSelection?()
        } else {
            super.cancelOperation(sender)
        }
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        item.action == #selector(copy(_:)) ? true : super.validateUserInterfaceItem(item)
    }
}

// MARK: - Search

extension IDECSVTableView: NSSearchFieldDelegate {
    func controlTextDidChange(_ notification: Notification) {
        let text = searchField.stringValue
        guard text != query else {
            return
        }
        // Filtering touches every cell, so wait for a pause in typing on a large file.
        searchTask?.cancel()
        searchTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(120))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else {
                return
            }
            query = text
            applySort()
            tableView.reloadData()
            updateFooter()
        }
    }

    /// Esc clears the search; with nothing to clear it hands the keyboard to the table.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(NSResponder.cancelOperation(_:)) else {
            return false
        }
        if searchField.stringValue.isEmpty {
            focus()
        } else {
            searchField.stringValue = ""
            controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        }
        return true
    }
}
