import AppKit
import Combine

@MainActor
final class LauncherView: PanelEffectView, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private let model: SearchViewModel
    private let queryField = NSTextField()
    private let searchIcon = NSImageView()
    private let footer = NSTextField(labelWithString: "")
    private let hints = NSTextField(labelWithString: "")
    private let updateButton = NSButton()
    private let scroll = NSScrollView()
    private let table = ResultsTable()
    private var subscriptions = Set<AnyCancellable>()
    private var pendingSearch: DispatchWorkItem?
    private var applyingSelection = false
    private var rowsChanged = true
    private var updateScheduled = false

    init(model: SearchViewModel) {
        self.model = model
        super.init(frame: NSRect(x: 0, y: 0, width: 680, height: 96))
        blendingMode = .behindWindow
        state = .active
        queryField.isBordered = false
        queryField.drawsBackground = false
        queryField.focusRingType = .none
        queryField.font = .systemFont(ofSize: 18)
        queryField.placeholderString = "Search..."
        searchIcon.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)
        queryField.delegate = self
        queryField.setAccessibilityLabel("Search")
        for label in [footer, hints] {
            label.font = .systemFont(ofSize: 11)
            label.textColor = .secondaryLabelColor
        }
        updateButton.isBordered = false
        updateButton.target = self
        updateButton.action = #selector(showUpdate)

        table.headerView = nil
        table.style = .plain
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .none
        table.intercellSpacing = .zero
        table.rowHeight = Theme.resultRowHeight + Theme.rowSpacing
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("result"))
        column.isEditable = false
        table.addTableColumn(column)
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(selectClickedRow)
        table.doubleAction = #selector(openClickedRow)
        table.resultMenu = { [weak self] row in self?.menu(for: row) }
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.documentView = table

        for child in [searchIcon, queryField, scroll, footer, hints, updateButton] as [NSView] {
            addSubview(child)
        }
        model.$results.sink { [weak self] _ in self?.rowsChanged = true }.store(in: &subscriptions)
        model.objectWillChange.sink { [weak self] in self?.scheduleUpdate() }.store(in: &subscriptions)
    }

    required init?(coder: NSCoder) { nil }

    private func scheduleUpdate() {
        guard !updateScheduled, window?.isVisible == true else { return }
        updateScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            updateScheduled = false
            if window?.isVisible == true { update() }
        }
    }

    func selectQuery() {
        guard window?.isKeyWindow == true else { return }
        window?.makeFirstResponder(queryField)
        queryField.selectText(nil)
    }

    func controlTextDidChange(_ notification: Notification) {
        model.query = queryField.stringValue
        pendingSearch?.cancel()
        let task = DispatchWorkItem { [weak self] in self?.finishSearch() }
        pendingSearch = task
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(25), execute: task)
    }

    func finishSearch() {
        guard let task = pendingSearch else { return }
        task.cancel()
        pendingSearch = nil
        if model.page == .main {
            model.performSearch(query: model.query)
        }
    }

    func update() {
        let hasRows = !model.results.isEmpty
        let desiredHeight = Theme.searchBarHeight + 38 + (hasRows ? Theme.resultListMaxHeight : 0)
        if let window, window.frame.height != desiredHeight || window.frame.width != 680 {
            var rect = window.frame
            rect.origin.y = rect.maxY - desiredHeight
            rect.size = NSSize(width: 680, height: desiredHeight)
            window.setFrame(rect, display: true)
        }
        if queryField.stringValue != model.query { queryField.stringValue = model.query }
        scroll.isHidden = !hasRows

        applyingSelection = true
        if rowsChanged {
            rowsChanged = false
            table.reloadData()
            if !model.results.isEmpty { table.scrollRowToVisible(model.selectedIndex) }
        }
        let selected = model.selectedIndex
        if hasRows && table.selectedRow != selected {
            table.selectRowIndexes(IndexSet(integer: selected), byExtendingSelection: false)
            table.scrollRowToVisible(selected)
        }
        applyingSelection = false
        for cell in table.visibleCells {
            cell.updateHighlight(isSelected: table.row(for: cell) == selected)
        }
        footer.stringValue = !model.query.isEmpty ? model.statusText : ""
        updateButton.isHidden = !footer.stringValue.isEmpty || model.pendingUpdateVersion == nil
        if let version = model.pendingUpdateVersion { updateButton.title = "Ainto \(version) is available" }
        var shortcuts: [String] = []
        if !model.currentActions.isEmpty { shortcuts.append("⌘ K  actions") }
        if hasRows { shortcuts.append("↑ ↓  navigate     ↵  open") }
        if !model.query.isEmpty { shortcuts.append("esc  clear") }
        hints.stringValue = shortcuts.joined(separator: "     ")
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let top = bounds.height - Theme.searchBarHeight
        let width = bounds.width
        searchIcon.frame = NSRect(x: 20, y: top + 15, width: 22, height: 22)
        queryField.frame = NSRect(x: 56, y: top + 13, width: max(0, width - 76), height: 26)
        scroll.frame = NSRect(x: 0, y: 48, width: width, height: max(0, top - 58))
        footer.frame = NSRect(x: 20, y: 11, width: 150, height: 16)
        updateButton.frame = NSRect(x: 12, y: 7, width: 175, height: 24)
        hints.sizeToFit()
        hints.setFrameOrigin(NSPoint(x: width - 20 - hints.frame.width, y: 11))
    }

    func numberOfRows(in tableView: NSTableView) -> Int { model.results.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let identifier = tableColumn?.identifier, model.results.indices.contains(row) else { return nil }
        let cell = table.makeView(withIdentifier: identifier, owner: self) as? LauncherCellView ?? LauncherCellView()
        cell.identifier = identifier
        let result = model.results[row]
        cell.configure(title: result.title, subtitle: result.subtitle, image: model.icon(for: result),
                       isSymbol: result.appPath == nil, isSelected: row == model.selectedIndex)
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let row = table.selectedRow
        if !applyingSelection, model.results.indices.contains(row), row != model.selectedIndex {
            model.selectedIndex = row
        }
    }

    @objc private func selectClickedRow() {
        guard model.results.indices.contains(table.clickedRow) else { return }
        if model.selectedIndex != table.clickedRow { model.selectedIndex = table.clickedRow }
        window?.makeFirstResponder(queryField)
    }

    @objc private func openClickedRow() {
        guard model.results.indices.contains(table.clickedRow) else { return }
        selectClickedRow()
        model.openSelected()
    }

    @objc private func showUpdate() { model.onShowUpdate?() }

    private func menu(for row: Int) -> NSMenu? {
        guard model.results.indices.contains(row), !model.results[row].actions.isEmpty else { return nil }
        let menu = NSMenu()
        for action in model.results[row].actions {
            let item = NSMenuItem(title: action.title, action: #selector(runAction(_:)), keyEquivalent: "")
            item.target = self
            item.image = NSImage(systemSymbolName: action.icon, accessibilityDescription: nil)
            item.representedObject = action
            menu.addItem(item)
        }
        return menu
    }

    @objc private func runAction(_ sender: NSMenuItem) {
        (sender.representedObject as? ActionItem)?.action()
    }
}

private final class ResultsTable: NSTableView {
    var resultMenu: ((Int) -> NSMenu?)?

    var visibleCells: [LauncherCellView] {
        let range = rows(in: visibleRect)
        guard range.location != NSNotFound else { return [] }
        return (range.location..<NSMaxRange(range)).compactMap {
            view(atColumn: 0, row: $0, makeIfNecessary: false) as? LauncherCellView
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        resultMenu?(row(at: convert(event.locationInWindow, from: nil)))
    }
}
