import ApelinProtocol
import UIKit

final class ComposerModelBar: ComposerSectionView {
    let button = ComposerButton.block(title: String(localized: "Select Model"), image: UIImage(named: "ComposerModel"))
    private let effortButton = ComposerButton.block(title: String(localized: "High"), image: UIImage(systemName: "brain"))
    private let tierButton = ComposerButton.block(title: String(localized: "Standard"), image: UIImage(systemName: "bolt"))
    let branchButton = ComposerButton.block(title: "", image: UIImage(systemName: "arrow.triangle.branch"))
    private let stopButton = ComposerButton.block(title: String(localized: "Stop"), image: UIImage(systemName: "stop.fill"), tint: .systemRed, border: .systemRed.withAlphaComponent(0.5))
    var onEffortChanged: ((AgentReasoningEffort) -> Void)?
    var onTierChanged: ((AgentServiceTier?) -> Void)?
    @objc private dynamic var cancelOutput: (() -> Void)?
    private var titles: [UIButton: (text: String, width: ComposerBarWidths.Item)] = [:]

    private var controls: [UIButton] {
        [button, effortButton, tierButton, branchButton, stopButton]
    }

    @objc override dynamic func initializeViews() {
        super.initializeViews()
        controls.forEach(addSubview)
        [effortButton, tierButton, branchButton].forEach { $0.showsMenuAsPrimaryAction = true }
        [effortButton, tierButton, branchButton, stopButton].forEach { setControl($0, visible: false) }
        setTitle(String(localized: "Stop"), on: stopButton)
        branchButton.accessibilityLabel = String(localized: "Branch")
        stopButton.accessibilityLabel = String(localized: "Stop Generating")
        stopButton.addAction(UIAction { [weak self] _ in self?.cancelOutput?() }, for: .touchUpInside)
        setModelName(nil)
        setVisible(true)
    }

    @objc dynamic func setModelName(_ name: String?) {
        updateControls { [self] in
            setTitle(name ?? String(localized: "Select Model"), on: button)
            button.accessibilityLabel = String(localized: "Select Model")
            button.accessibilityValue = name
        }
    }

    @objc dynamic func setVisible(_ visible: Bool) {
        handOver(visible: visible)
        updateControls { [self] in
            isUserInteractionEnabled = visible
            accessibilityElementsHidden = !visible
            preferredHeight = visible ? button.intrinsicContentSize.height : 0
        }
    }

    func setEfforts(_ efforts: [AgentReasoningEffort], selected: AgentReasoningEffort?) {
        setMenu(on: effortButton, label: String(localized: "Reasoning Effort"), options: efforts, selected: selected ?? .high, title: Self.title(for:)) { [weak self] effort in
            self?.setEfforts(efforts, selected: effort)
            self?.onEffortChanged?(effort)
        }
    }

    func setTiers(_ tiers: [AgentServiceTier], selected: AgentServiceTier?) {
        setMenu(on: tierButton, label: String(localized: "Speed"), options: tiers.isEmpty ? [] : [nil] + tiers, selected: selected, title: Self.title(for:)) { [weak self] tier in
            self?.setTiers(tiers, selected: tier)
            self?.onTierChanged?(tier)
        }
    }

    /// Without a branch there is no button.
    @objc dynamic func setBranch(_ name: String?) {
        guard name != branchButton.accessibilityValue || (name != nil) != branchButton.isUserInteractionEnabled else { return }
        updateControls { [self] in
            // A button on its way out keeps the name it had.
            name.map { setTitle($0, on: branchButton) }
            branchButton.accessibilityValue = name
            setControl(branchButton, visible: name != nil)
        }
    }

    @objc dynamic func setOutputCancellation(_ cancel: (() -> Void)?) {
        cancelOutput = cancel
        updateControls { [self] in setControl(stopButton, visible: cancel != nil) }
    }

    private func setMenu<Option: Equatable>(
        on control: UIButton, label: String, options: [Option], selected: Option,
        title: (Option) -> String, onSelect: @escaping (Option) -> Void,
    ) {
        let current = title(selected)
        updateControls { [self] in
            setControl(control, visible: !options.isEmpty)
            setTitle(current, on: control)
            control.accessibilityLabel = label
            control.accessibilityValue = current
        }
        control.menu = UIMenu(children: options.map { option in
            UIAction(title: title(option), state: option == selected ? .on : .off) { _ in onSelect(option) }
        })
    }

    @objc private dynamic func setTitle(_ title: String, on control: UIButton) {
        func width(titled title: String?) -> CGFloat {
            control.configuration?.title = title
            control.updateConfiguration()
            return control.intrinsicContentSize.width
        }
        guard titles[control]?.text != title else { return }
        let icon = width(titled: nil)
        titles[control] = (title, .init(full: width(titled: title), icon: icon, isName: control === button || control === branchButton))
    }

    @objc private dynamic func setControl(_ control: UIButton, visible: Bool) {
        control.alpha = visible ? 1 : 0
        control.isUserInteractionEnabled = visible
        control.accessibilityElementsHidden = !visible
    }

    @objc private dynamic func updateControls(_ changes: @escaping () -> Void) {
        performAnimated { [self] in
            changes()
            setNeedsLayout()
            layoutIfNeeded()
        }
    }

    private static func title(for effort: AgentReasoningEffort) -> String {
        switch effort {
        case .off: String(localized: "Off")
        case .minimal: String(localized: "Minimal")
        case .low: String(localized: "Low")
        case .medium: String(localized: "Medium")
        case .high: String(localized: "High")
        case .xhigh: String(localized: "Extra High")
        case .max: String(localized: "Maximum")
        }
    }

    private static func title(for tier: AgentServiceTier?) -> String {
        switch tier {
        case nil: String(localized: "Standard")
        case .priority: String(localized: "Fast")
        case .ultrafast: String(localized: "Ultrafast")
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0 else { return }
        let spacing: CGFloat = 10
        let shown = controls.filter(\.isUserInteractionEnabled)
        let items = shown.map { titles[$0]?.width ?? .init(full: $0.intrinsicContentSize.width, icon: $0.intrinsicContentSize.width) }
        let yielding = [stopButton, tierButton, effortButton, branchButton].compactMap(shown.firstIndex(of:))
        let widths = ComposerBarWidths.fit(items, yielding: yielding, spacing: spacing, in: bounds.width)
        let total = widths.reduce(0, +) + spacing * CGFloat(max(shown.count - 1, 0))
        var x = max(0, (bounds.width - total) / 2)
        for control in controls {
            let position = shown.firstIndex(of: control)
            let width = position.map { widths[$0] } ?? titles[control]?.width.full ?? control.intrinsicContentSize.width
            if let position, let title = titles[control]?.text {
                let fitting = width > items[position].icon ? title : nil
                if control.configuration?.title != fitting {
                    control.configuration?.title = fitting
                    control.updateConfiguration()
                }
            }
            control.frame = directionalFrame(CGRect(x: x, y: 0, width: width, height: button.intrinsicContentSize.height))
            if position != nil {
                x += width + spacing
            }
        }
    }
}
