import AppKit
import MacHelper

@MainActor
final class AssistantListView: NSView, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    private enum Row { case section(AssistantEntry.Section), assistant(AssistantEntry) }
    private let search = NSSearchField()
    private let table = NSTableView()
    private let empty = NSTextField(wrappingLabelWithString: L("No matching assistants"))
    private var rows = [Row]()
    private var selecting = false
    private var selected: AssistantEntry?
    private var saved: AIProvider?
    var choose: ((AssistantEntry) -> Void)?
    func setEnabled(_ flag: Bool) { table.isEnabled = flag; search.isEnabled = flag }

    override init(frame: NSRect) {
        super.init(frame: frame)
        let title = NSTextField(labelWithString: L("AI Connection"))
        title.font = .systemFont(ofSize: 20, weight: .semibold)
        search.placeholderString = L("Search assistants")
        search.setAccessibilityLabel(L("Search assistants")); search.delegate = self
        let scroll = NSScrollView(); scroll.documentView = table; scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true; scroll.drawsBackground = false
        let column = NSTableColumn(identifier: .init("assistant"))
        column.resizingMask = .autoresizingMask; table.addTableColumn(column)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle; table.headerView = nil
        table.backgroundColor = .clear; table.style = .sourceList; table.rowSizeStyle = .medium
        table.setAccessibilityLabel(L("AI service")); table.delegate = self; table.dataSource = self
        empty.textColor = .secondaryLabelColor
        for v in [title, search, scroll, empty] { addSubview(v); v.translatesAutoresizingMaskIntoConstraints = false }
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12), title.topAnchor.constraint(equalTo: topAnchor, constant: 22),
            title.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
            search.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 12), search.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            search.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            scroll.topAnchor.constraint(equalTo: search.bottomAnchor, constant: 8), scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor), scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            empty.topAnchor.constraint(equalTo: scroll.topAnchor, constant: 12), empty.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            empty.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10)
        ])
        reload()
    }
    required init?(coder: NSCoder) { fatalError() }
    func display(_ entry: AssistantEntry, saved: AIProvider) {
        selected = entry; self.saved = saved; reload()
    }
    func controlTextDidChange(_ obj: Notification) { reload() }
    private func reload() {
        selecting = true; defer { selecting = false }
        rows.removeAll()
        for section in AssistantEntry.Section.allCases {
            let entries = AssistantDirectory.entries.filter { $0.section == section && ($0.matches(search.stringValue) || L($0.name).localizedCaseInsensitiveContains(search.stringValue)) }
            if !entries.isEmpty { rows.append(.section(section)); rows += entries.map { .assistant($0) } }
        }
        table.reloadData(); empty.isHidden = !rows.isEmpty
        if let i = rows.firstIndex(where: { if case .assistant(let item) = $0 { return item == selected }; return false }) {
            table.selectRowIndexes(IndexSet(integer: i), byExtendingSelection: false)
        } else { table.deselectAll(nil) }
    }
    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { if case .assistant = rows[row] { return true }; return false }
    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool { if case .section = rows[row] { return true }; return false }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let name: String
        switch rows[row] {
        case .section(let section):
            let label = NSTextField(labelWithString: L(section.rawValue))
            label.font = .systemFont(ofSize: 11, weight: .semibold); label.textColor = .secondaryLabelColor
            return label
        case .assistant(let entry):
            name = L(entry.name)
            let inUse = saved.map { entry.methods.contains($0) } ?? false
            let field = NSTextField(labelWithString: name); field.lineBreakMode = .byTruncatingTail
            let check = NSImageView(image: NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: L("In use"))!)
            check.contentTintColor = .controlAccentColor; check.isHidden = !inUse
            let h = NSStackView(views: [field, NSView(), check]); h.spacing = 3
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            h.setAccessibilityLabel(inUse ? name + ", " + L("In use") : name)
            return h
        }
    }
    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !selecting, rows.indices.contains(table.selectedRow), case .assistant(let item) = rows[table.selectedRow], item != selected else { return }
        choose?(item)
    }
}
