import SnapKit
import Then
import UIKit

enum FormImage: Equatable {
    case system(String), symbol(systemName: String, UIImage.SymbolWeight), named(String), rendered(UIImage, id: String)

    var uiImage: UIImage? {
        switch self {
        case let .system(name): UIImage(systemName: name)
        case let .symbol(name, weight): UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(weight: weight))
        case let .named(name): UIImage(named: name)
        case let .rendered(image, _): image
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case let (.system(a), .system(b)), let (.named(a), .named(b)), let (.rendered(_, a), .rendered(_, b)): a == b
        case let (.symbol(a, wa), .symbol(b, wb)): a == b && wa == wb
        default: false
        }
    }
}

struct FormA11yAction: Equatable {
    let name: String
    let handler: () -> Bool
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.name == rhs.name
    }
}

struct FormAccessibility: Equatable {
    var label, value, hint: String?
    var traits: UIAccessibilityTraits?
    var isElement: Bool?
    var customActions: [FormA11yAction] = []
}

struct FormSection {
    let id: String
    var header, footer: String?
    var rows: [FormRow]

    init(_ id: String, header: String? = nil, footer: String? = nil, rows: [FormRow]) {
        self.id = id
        self.header = header
        self.footer = footer
        self.rows = rows
    }
}

struct FormRow: Equatable {
    enum ValueStyle: Equatable { case plain, value1, subtitle, stacked, explanatory }

    struct ValueContent: Equatable {
        var title: String
        var detail: String?
        var style: ValueStyle = .value1
        var image: FormImage?
        var imageTint, textColor, detailColor: UIColor?
        var imageMaxSize: CGFloat?
        var reserveImageSize = false
        var textFont, detailFont: UIFont?
        var textLines, detailLines: Int?
        var textLineBreak: NSLineBreakMode?
        var accessory: UITableViewCell.AccessoryType = .none
        var spinner = false
        var toggle: Bool?
        var hasAccessoryView = false
        var centered = false
    }

    enum Kind: Equatable {
        case value(ValueContent), toggle(title: String, isOn: Bool), waiting(String), view(tag: AnyHashable), custom(reuseID: String, tag: AnyHashable)

        var cellKey: String {
            switch self {
            case .value, .toggle: "std"
            case .waiting: "wait"
            case .view: "view"
            case let .custom(id, _): "c:\(id)"
            }
        }
    }

    let id: String
    let kind: Kind
    var isEnabled = true
    var isSelectable = false
    var copyText: String?
    var a11y: FormAccessibility?
    // Non-equatable closures are synced into FormList.rowsByID on every apply(_:).
    var onSelect: (() -> Void)?
    var onToggle: ((Bool) -> Void)?
    var contextMenu: (() -> UIMenu?)?
    var swipeActions: (() -> UISwipeActionsConfiguration?)?
    var cellView: UITableViewCell?
    var accessoryView: (() -> UIView)?
    var configureCustom: ((UITableViewCell) -> Void)?

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.kind == rhs.kind && lhs.isEnabled == rhs.isEnabled
            && lhs.isSelectable == rhs.isSelectable && lhs.copyText == rhs.copyText && lhs.a11y == rhs.a11y
    }

    static func value(
        _ id: String, title: String, detail: String? = nil, style: ValueStyle = .value1,
        systemImage: String? = nil, image: FormImage? = nil, tint: UIColor? = nil,
        imageMaxSize: CGFloat? = nil, reserveImageSize: Bool = false,
        textColor: UIColor? = nil, detailColor: UIColor? = nil, textFont: UIFont? = nil, detailFont: UIFont? = nil,
        textLines: Int? = nil, detailLines: Int? = nil, textLineBreak: NSLineBreakMode? = nil,
        accessory: UITableViewCell.AccessoryType = .none, spinner: Bool = false, toggle: Bool? = nil, onToggle: ((Bool) -> Void)? = nil, accessoryView: (() -> UIView)? = nil, centered: Bool = false, enabled: Bool = true,
        copyText: String? = nil, a11y: FormAccessibility? = nil,
        swipe: (() -> UISwipeActionsConfiguration?)? = nil, menu: (() -> UIMenu?)? = nil, onSelect: (() -> Void)? = nil,
    ) -> Self {
        Self(
            id: id,
            kind: .value(ValueContent(
                title: title, detail: detail, style: style, image: image ?? systemImage.map(FormImage.system),
                imageTint: tint, textColor: textColor, detailColor: detailColor, imageMaxSize: imageMaxSize,
                reserveImageSize: reserveImageSize, textFont: textFont, detailFont: detailFont,
                textLines: textLines, detailLines: detailLines, textLineBreak: textLineBreak,
                accessory: accessory, spinner: spinner, toggle: toggle, hasAccessoryView: accessoryView != nil, centered: centered,
            )),
            isEnabled: enabled, isSelectable: onSelect != nil && enabled, copyText: copyText, a11y: a11y,
            onSelect: onSelect, onToggle: onToggle, contextMenu: menu, swipeActions: swipe, accessoryView: accessoryView,
        )
    }

    static func action(_ id: String, title: String, destructive: Bool = false, enabled: Bool = true, onSelect: @escaping () -> Void) -> Self {
        let color: UIColor = enabled ? (destructive ? .systemRed : .tintColor) : .tertiaryLabel
        return Self(
            id: id, kind: .value(ValueContent(title: title, style: .plain, textColor: color)),
            isEnabled: enabled, isSelectable: enabled,
            a11y: FormAccessibility(traits: enabled ? [.button] : [.button, .notEnabled]), onSelect: onSelect,
        )
    }

    static func checkmark(_ id: String, title: String, selected: Bool, onSelect: @escaping () -> Void) -> Self {
        Self(
            id: id, kind: .value(ValueContent(title: title, style: .plain, accessory: selected ? .checkmark : .none)),
            isSelectable: true, a11y: FormAccessibility(traits: selected ? [.button, .selected] : [.button]), onSelect: onSelect,
        )
    }

    static func toggle(_ id: String, title: String, isOn: Bool, onChange: @escaping (Bool) -> Void) -> Self {
        Self(id: id, kind: .toggle(title: title, isOn: isOn), onToggle: onChange)
    }

    static func waiting(_ id: String = "waiting", text: String = String(localized: "Loading…")) -> Self {
        Self(id: id, kind: .waiting(text), isEnabled: false)
    }

    static func view(_ id: String, cell: UITableViewCell, tag: AnyHashable = 0, selectable: Bool = false, onSelect: (() -> Void)? = nil) -> Self {
        Self(id: id, kind: .view(tag: tag), isSelectable: selectable || onSelect != nil, onSelect: onSelect, cellView: cell)
    }

    static func custom(_ id: String, reuseID: String, tag: AnyHashable, selectable: Bool = false, onSelect: (() -> Void)? = nil, configure: @escaping (UITableViewCell) -> Void) -> Self {
        Self(id: id, kind: .custom(reuseID: reuseID, tag: tag), isSelectable: selectable || onSelect != nil, onSelect: onSelect, configureCustom: configure)
    }
}

/// Shared diffable list driver for `FormTableController` and `WelcomeListPage`.
@MainActor
final class FormList: NSObject, UITableViewDelegate {
    private static let standardReuseID = "form.standard"
    private static let waitingReuseID = "form.waiting"
    private static let toggleActionID = UIAction.Identifier("form.toggle")

    private unowned let tableView: UITableView
    private var sectionMeta: [String: (header: String?, footer: String?)] = [:]
    private var rowsByID: [String: FormRow] = [:]
    @objc dynamic var rowHeight: ((String) -> CGFloat)?

    lazy var dataSource: TableDataSource<String, String, FormRow> = {
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: Self.standardReuseID)
        tableView.register(WaitingTableCell.self, forCellReuseIdentifier: Self.waitingReuseID)
        let source = TableDataSource<String, String, FormRow>(tableView: tableView, identifier: \.id) { [weak self] table, indexPath, row in
            self?.makeCell(in: table, at: indexPath, row: row)
        }
        source.headerTitle = { [weak self] in self?.sectionMeta[$0]?.header }
        source.footerTitle = { [weak self] in self?.sectionMeta[$0]?.footer }
        return source
    }()

    init(tableView: UITableView) {
        self.tableView = tableView
        super.init()
    }

    func apply(_ sections: [FormSection], changedIDs: Set<String> = [], animatingDifferences: Bool? = nil) {
        var meta: [String: (String?, String?)] = [:]
        var nextRows: [String: FormRow] = [:]
        var hasSwipe = false
        var canReconfigure = true
        for section in sections {
            meta[section.id] = (section.header, section.footer)
            for row in section.rows {
                hasSwipe = hasSwipe || row.swipeActions != nil
                if let old = rowsByID[row.id] {
                    if old.kind.cellKey != row.kind.cellKey {
                        canReconfigure = false
                    }
                    if case let .view(tag) = row.kind, case let .view(oldTag) = old.kind, oldTag != tag || changedIDs.contains(row.id) {
                        canReconfigure = false
                    }
                }
                nextRows[row.id] = row
            }
        }
        sectionMeta = meta
        rowsByID = nextRows
        dataSource.allowsEditing = hasSwipe
        dataSource.update(sections.map { ($0.id, $0.rows) }, reconfigure: canReconfigure, changedItems: changedIDs, animatingDifferences: animatingDifferences)
    }

    private func makeCell(in tableView: UITableView, at indexPath: IndexPath, row: FormRow) -> UITableViewCell {
        let live = rowsByID[row.id] ?? row
        switch row.kind {
        case .view:
            return live.cellView ?? UITableViewCell()
        case let .waiting(text):
            let cell = tableView.dequeueReusableCell(withIdentifier: Self.waitingReuseID, for: indexPath)
            (cell as? WaitingTableCell)?.show(text)
            return cell
        case let .custom(reuseID, _):
            let cell = tableView.dequeueReusableCell(withIdentifier: reuseID, for: indexPath)
            live.configureCustom?(cell)
            return cell
        case let .toggle(title, isOn):
            let cell = tableView.dequeueReusableCell(withIdentifier: Self.standardReuseID, for: indexPath)
            let existing = cell.accessoryView as? FormSwitch
            reset(cell, keepingAccessory: existing != nil)
            var content = cell.defaultContentConfiguration()
            content.text = title
            cell.contentConfiguration = content
            cell.selectionStyle = .none
            configureSwitch(on: cell, existing: existing, rowID: row.id, isOn: isOn, label: nil, enabled: row.isEnabled)
            return cell
        case let .value(v):
            let cell = tableView.dequeueReusableCell(withIdentifier: Self.standardReuseID, for: indexPath)
            let wantsSwitch = !v.spinner && v.toggle != nil
            let existing = wantsSwitch ? (cell.accessoryView as? FormSwitch) : nil
            reset(cell, keepingAccessory: existing != nil)
            var content: UIListContentConfiguration = switch v.style {
            case .plain: cell.defaultContentConfiguration()
            case .value1: .valueCell()
            case .subtitle: .subtitleCell()
            case .stacked: .stackedValueCell()
            case .explanatory: .explanatoryCell()
            }
            content.text = v.title
            content.secondaryText = v.detail
            content.image = v.image?.uiImage
            v.imageTint.map { content.imageProperties.tintColor = $0 }
            if let size = v.imageMaxSize {
                content.imageProperties.maximumSize = CGSize(width: size, height: size)
                if v.reserveImageSize {
                    content.imageProperties.reservedLayoutSize = CGSize(width: size, height: size)
                }
            }
            v.textColor.map { content.textProperties.color = $0 }
            v.detailColor.map { content.secondaryTextProperties.color = $0 }
            v.textFont.map { content.textProperties.font = $0 }
            v.detailFont.map { content.secondaryTextProperties.font = $0 }
            v.textLines.map { content.textProperties.numberOfLines = $0 }
            v.detailLines.map { content.secondaryTextProperties.numberOfLines = $0 }
            v.textLineBreak.map { content.textProperties.lineBreakMode = $0 }
            if v.centered {
                content.textProperties.alignment = .center
            }
            cell.contentConfiguration = content
            if v.spinner {
                cell.accessoryView = UIActivityIndicatorView(style: .medium).then { $0.startAnimating() }
            } else if let isOn = v.toggle {
                configureSwitch(on: cell, existing: existing, rowID: row.id, isOn: isOn, label: v.title, enabled: row.isEnabled)
            } else if let makeAccessory = live.accessoryView {
                cell.accessoryView = makeAccessory()
            } else {
                cell.accessoryType = v.accessory
            }
            cell.selectionStyle = row.isSelectable ? .default : .none
            applyAccessibility(row.a11y, rowID: row.id, to: cell)
            return cell
        }
    }

    private func configureSwitch(on cell: UITableViewCell, existing: FormSwitch?, rowID: String, isOn: Bool, label: String?, enabled: Bool) {
        let sameRow = existing?.rowID == rowID
        let toggle = existing ?? FormSwitch()
        toggle.rowID = rowID
        toggle.accessibilityLabel = label
        toggle.isEnabled = enabled
        if sameRow {
            if toggle.isOn != isOn {
                toggle.setOn(isOn, animated: cell.window != nil && !UIAccessibility.isReduceMotionEnabled)
            }
        } else {
            toggle.isOn = isOn
        }
        toggle.addAction(UIAction(identifier: Self.toggleActionID) { [weak self] action in
            if let sender = action.sender as? UISwitch {
                self?.rowsByID[rowID]?.onToggle?(sender.isOn)
            }
        }, for: .valueChanged)
        if cell.accessoryView !== toggle {
            cell.accessoryView = toggle
        }
    }

    private func reset(_ cell: UITableViewCell, keepingAccessory: Bool = false) {
        if !keepingAccessory {
            cell.accessoryView = nil
        }
        cell.accessoryType = .none
        cell.isAccessibilityElement = false
        cell.accessibilityLabel = nil
        cell.accessibilityValue = nil
        cell.accessibilityHint = nil
        cell.accessibilityTraits = []
        cell.accessibilityCustomActions = nil
    }

    private func applyAccessibility(_ a11y: FormAccessibility?, rowID: String, to cell: UITableViewCell) {
        guard let a11y else { return }
        cell.isAccessibilityElement = a11y.isElement ?? (a11y.label != nil)
        cell.accessibilityLabel = a11y.label
        cell.accessibilityValue = a11y.value
        cell.accessibilityHint = a11y.hint
        cell.accessibilityTraits = a11y.traits ?? []
        guard !a11y.customActions.isEmpty else { return }
        cell.accessibilityCustomActions = a11y.customActions.enumerated().map { index, action in
            UIAccessibilityCustomAction(name: action.name) { [weak self] _ in
                guard let actions = self?.rowsByID[rowID]?.a11y?.customActions, actions.indices.contains(index) else { return false }
                return actions[index].handler()
            }
        }
    }

    @objc dynamic func tableView(_: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
        guard let rowHeight, let id = dataSource.itemIdentifier(for: indexPath) else { return UITableView.automaticDimension }
        return rowHeight(id)
    }

    @objc dynamic func tableView(_: UITableView, shouldHighlightRowAt indexPath: IndexPath) -> Bool {
        dataSource.value(at: indexPath)?.isSelectable ?? false
    }

    @objc dynamic func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let row = dataSource.value(at: indexPath), row.isEnabled else { return }
        rowsByID[row.id]?.onSelect?()
    }

    @objc dynamic func tableView(_: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath, point _: CGPoint) -> UIContextMenuConfiguration? {
        guard let row = dataSource.value(at: indexPath) else { return nil }
        if let menu = rowsByID[row.id]?.contextMenu?() {
            return UIContextMenuConfiguration(actionProvider: { _ in menu })
        }
        return row.copyText.map(UIContextMenuConfiguration.copy)
    }

    @objc dynamic func tableView(_: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        dataSource.value(at: indexPath).flatMap { rowsByID[$0.id]?.swipeActions?() }
    }
}

/// Declarative inset-grouped table built on `TableController` + `FormList`.
class FormTableController: TableController {
    @objc dynamic lazy var formList = FormList(tableView: tableView)
    var formDataSource: TableDataSource<String, String, FormRow> {
        formList.dataSource
    }

    init() {
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable) required init?(coder _: NSCoder) {
        fatalError("Use init()")
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        (tableView.tableFooterView as? TableFootnoteView)?.fit(in: tableView)
    }

    func apply(_ sections: [FormSection], changedIDs: Set<String> = [], animatingDifferences: Bool? = nil) {
        formList.apply(sections, changedIDs: changedIDs, animatingDifferences: animatingDifferences)
    }

    override func tableView(_ tableView: UITableView, shouldHighlightRowAt indexPath: IndexPath) -> Bool {
        formList.tableView(tableView, shouldHighlightRowAt: indexPath)
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        formList.tableView(tableView, didSelectRowAt: indexPath)
    }

    override func tableView(_ tableView: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath, point: CGPoint) -> UIContextMenuConfiguration? {
        formList.tableView(tableView, contextMenuConfigurationForRowAt: indexPath, point: point)
    }

    override func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        formList.tableView(tableView, trailingSwipeActionsConfigurationForRowAt: indexPath)
    }
}

private final class FormSwitch: UISwitch {
    var rowID: String?
}

private final class WaitingTableCell: UITableViewCell {
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let label = UILabel.styled(color: .secondaryLabel)

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        isAccessibilityElement = true
        accessibilityTraits = .staticText
        let row = UIStackView.make([spinner, label], axis: .horizontal, spacing: 12, alignment: .center)
        contentView.addSubview(row)
        row.snp.makeConstraints { $0.edges.equalTo(contentView.layoutMarginsGuide) }
    }

    @available(*, unavailable) required init?(coder _: NSCoder) {
        fatalError("Use init(style:reuseIdentifier:)")
    }

    @objc dynamic func show(_ text: String) {
        spinner.startAnimating()
        label.text = text
        accessibilityLabel = text
    }
}

// MARK: - Shared UIKit Primitives

extension UILabel {
    static func styled(
        _ text: String? = nil, style: UIFont.TextStyle = .body, font: UIFont? = nil,
        color: UIColor = .label, lines: Int = 0, alignment: NSTextAlignment = .natural,
    ) -> UILabel {
        UILabel().then {
            $0.text = text
            $0.font = font ?? .preferredFont(forTextStyle: style)
            $0.adjustsFontForContentSizeCategory = true
            $0.textColor = color
            $0.numberOfLines = lines
            $0.textAlignment = alignment
        }
    }
}

extension UITableViewCell {
    static func formField(_ input: UIView, minHeight: CGFloat = 52) -> UITableViewCell {
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        cell.selectionStyle = .none
        cell.isAccessibilityElement = false
        cell.contentView.addSubview(input)
        input.snp.makeConstraints { $0.edges.equalTo(cell.contentView.layoutMarginsGuide) }
        // SnapKit would turn off contentView's autoresizing mask, and the cell could no longer hold its width:
        // one long line then stretched the field past the screen (#121).
        cell.contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: minHeight).isActive = true
        return cell
    }
}

extension UITextField {
    static func formField(
        placeholder: String? = nil, accessibilityLabel: String? = nil, text: String? = nil,
        secure: Bool = false, keyboard: UIKeyboardType = .default, contentType: UITextContentType? = nil,
        autocapitalization: UITextAutocapitalizationType = .none, autocorrection: UITextAutocorrectionType = .no,
        returnKey: UIReturnKeyType = .done, onChange: (() -> Void)? = nil, onReturn: (() -> Void)? = nil,
    ) -> UITextField {
        UITextField().then { field in
            field.font = .preferredFont(forTextStyle: .body)
            field.adjustsFontForContentSizeCategory = true
            field.placeholder = placeholder
            field.accessibilityLabel = accessibilityLabel ?? placeholder
            field.text = text
            field.isSecureTextEntry = secure
            field.keyboardType = keyboard
            field.textContentType = contentType
            field.autocapitalizationType = autocapitalization
            field.autocorrectionType = autocorrection
            field.spellCheckingType = autocorrection == .no ? .no : .default
            field.smartDashesType = .no
            field.smartQuotesType = .no
            field.clearButtonMode = .whileEditing
            field.returnKeyType = returnKey
            if let onChange {
                field.addAction(UIAction { _ in onChange() }, for: .editingChanged)
            }
            if let onReturn {
                field.addAction(UIAction { _ in onReturn() }, for: .editingDidEndOnExit)
            }
        }
    }
}

extension UIStackView {
    static func make(_ views: [UIView] = [], axis: NSLayoutConstraint.Axis = .vertical, spacing: CGFloat = 0, alignment: Alignment = .fill) -> UIStackView {
        UIStackView(arrangedSubviews: views).then {
            $0.axis = axis
            $0.spacing = spacing
            $0.alignment = alignment
        }
    }
}

extension UIBarButtonItem {
    static func spinner(label: String = String(localized: "Waiting")) -> UIBarButtonItem {
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.isAccessibilityElement = true
        spinner.accessibilityLabel = label
        spinner.startAnimating()
        return UIBarButtonItem(customView: spinner)
    }

    static func moreMenu(label: String = String(localized: "More"), _ items: [UIMenuElement]) -> UIBarButtonItem {
        UIBarButtonItem(image: UIImage(systemName: "ellipsis"), menu: UIMenu(children: items)).then { $0.accessibilityLabel = label }
    }

    static func deferredMoreMenu(label: String = String(localized: "More"), _ provider: @escaping () -> [UIMenuElement]) -> UIBarButtonItem {
        moreMenu(label: label, [UIDeferredMenuElement.uncached { $0(provider()) }])
    }

    static func closeButton(_ action: @escaping () -> Void) -> UIBarButtonItem {
        icon(systemName: "xmark", label: String(localized: "Close"), action)
    }

    static func icon(systemName: String, label: String, _ action: @escaping () -> Void) -> UIBarButtonItem {
        UIBarButtonItem(image: UIImage(systemName: systemName), primaryAction: UIAction { _ in action() }).then { $0.accessibilityLabel = label }
    }

    static func text(_ title: String, style: UIBarButtonItem.Style = .plain, _ action: @escaping () -> Void) -> UIBarButtonItem {
        UIBarButtonItem(title: title, primaryAction: UIAction { _ in action() }).then { $0.style = style }
    }
}

extension UISwipeActionsConfiguration {
    static func destructive(_ title: String, symbol: String? = "trash", fullSwipe: Bool = true, _ action: @escaping (@escaping (Bool) -> Void) -> Void) -> UISwipeActionsConfiguration {
        let item = UIContextualAction(style: .destructive, title: title) { _, _, done in action(done) }
        item.image = symbol.flatMap(UIImage.init(systemName:))
        return UISwipeActionsConfiguration(actions: [item]).then { $0.performsFirstActionWithFullSwipe = fullSwipe }
    }
}

extension UIContextMenuConfiguration {
    static func copy(_ text: String) -> UIContextMenuConfiguration {
        UIContextMenuConfiguration(actionProvider: { _ in
            UIMenu(children: [UIAction(title: String(localized: "Copy"), image: UIImage(systemName: "doc.on.doc")) { _ in UIPasteboard.general.string = text }])
        })
    }
}

extension UIViewController {
    func dismissOrPop(animated: Bool = true) {
        guard let nav = navigationController else { dismiss(animated: animated); return }
        if nav.viewControllers.first === self {
            nav.dismiss(animated: animated)
        } else {
            nav.popViewController(animated: animated)
        }
    }

    func installSearch(placeholder: String? = nil, updater: UISearchResultsUpdating) -> UISearchController {
        let search = UISearchController(searchResultsController: nil)
        search.obscuresBackgroundDuringPresentation = false
        search.searchResultsUpdater = updater
        search.searchBar.placeholder = placeholder
        navigationItem.searchController = search
        navigationItem.hidesSearchBarWhenScrolling = false
        definesPresentationContext = true
        return search
    }

    func presentASCIIInput(
        title: String, message: String, text: String? = nil, placeholder: String,
        accessibilityLabel: String, confirmTitle: String, onConfirm: @escaping (String) -> Void,
    ) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addTextField {
            $0.text = text
            $0.placeholder = placeholder
            $0.autocapitalizationType = .none
            $0.autocorrectionType = .no
            $0.spellCheckingType = .no
            $0.keyboardType = .asciiCapable
            $0.clearButtonMode = .whileEditing
            $0.accessibilityLabel = accessibilityLabel
        }
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: confirmTitle, style: .default) { [weak alert] _ in
            onConfirm(alert?.textFields?.first?.text?.trimmingCharacters(in: .whitespaces) ?? "")
        })
        present(alert, animated: true)
    }
}

extension UITableViewController {
    func installRefresh(_ action: @escaping () -> Void) {
        refreshControl = UIRefreshControl().then { $0.addAction(UIAction { _ in action() }, for: .valueChanged) }
    }

    func showErrorEmptyState(_ message: String) {
        tableView.backgroundView = EmptyStateView(symbolName: "exclamationmark.triangle", title: String(localized: "Error"), text: message)
    }
}

extension Bundle {
    var apelinVersion: String {
        "\(infoDictionary?["CFBundleShortVersionString"] as? String ?? "?") (\(infoDictionary?["CFBundleVersion"] as? String ?? "?"))"
    }
}

/// Shared read-only selectable monospaced text page (skills and open-source licenses).
final class MonospacedTextViewController: UIViewController {
    private let attributed: NSAttributedString

    init(title: String, attributedText: NSAttributedString) {
        attributed = attributedText
        super.init(nibName: nil, bundle: nil)
        self.title = title
    }

    @available(*, unavailable) required init?(coder _: NSCoder) {
        fatalError("Use init(title:attributedText:)")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGroupedBackground
        navigationItem.largeTitleDisplayMode = .never
        let textView = UITextView().then {
            $0.isEditable = false
            $0.isSelectable = true
            $0.backgroundColor = .clear
            $0.adjustsFontForContentSizeCategory = true
            $0.textContainerInset = UIEdgeInsets(top: 16, left: 12, bottom: 16, right: 12)
            $0.attributedText = attributed
        }
        view.addSubview(textView)
        textView.snp.makeConstraints { $0.edges.equalTo(view.safeAreaLayoutGuide) }
    }
}

/// Multi-line text view with a body-sized placeholder label, shared by instructions and memory editors.
final class PlaceholderTextView: UITextView {
    private let placeholderLabel = UILabel.styled(color: .placeholderText).then {
        $0.isAccessibilityElement = false
        $0.isUserInteractionEnabled = false
    }

    override var text: String! {
        didSet { updatePlaceholder() }
    }

    init(placeholder: String, accessibilityLabel: String) {
        super.init(frame: .zero, textContainer: nil)
        font = .preferredFont(forTextStyle: .body)
        adjustsFontForContentSizeCategory = true
        backgroundColor = .clear
        isScrollEnabled = false
        textContainerInset = .zero
        textContainer.lineFragmentPadding = 0
        self.accessibilityLabel = accessibilityLabel
        placeholderLabel.text = placeholder
        addSubview(placeholderLabel)
        placeholderLabel.snp.makeConstraints { $0.top.leading.trailing.equalTo(frameLayoutGuide) }
        updatePlaceholder()
    }

    @available(*, unavailable) required init?(coder _: NSCoder) {
        fatalError("Use init(placeholder:accessibilityLabel:)")
    }

    @objc dynamic func updatePlaceholder() {
        let empty = (text ?? "").isEmpty
        placeholderLabel.isHidden = !empty
        accessibilityHint = empty ? placeholderLabel.text : nil
    }
}
