import ApelinProtocol
import UIKit

final class ComposerModelBar: ComposerSectionView {
    let button = ComposerButton.block(title: String(localized: "Select Model"), image: UIImage(named: "ComposerModel"))
    private let effortButton = ComposerButton.block(title: String(localized: "High"), image: UIImage(systemName: "brain"))
    private let tierButton = ComposerButton.block(title: String(localized: "Standard"), image: UIImage(systemName: "bolt"))
    private let stopButton = ComposerButton.block(title: String(localized: "Stop"), image: UIImage(systemName: "stop.fill"), tint: .systemRed, border: .systemRed.withAlphaComponent(0.5))
    var onEffortChanged: ((AgentReasoningEffort) -> Void)?
    var onTierChanged: ((AgentServiceTier?) -> Void)?
    @objc private dynamic var cancelOutput: (() -> Void)?

    @objc override dynamic func initializeViews() {
        super.initializeViews()
        [button, effortButton, tierButton, stopButton].forEach(addSubview)
        [effortButton, tierButton].forEach { $0.showsMenuAsPrimaryAction = true }
        [effortButton, tierButton, stopButton].forEach { setControl($0, visible: false) }
        stopButton.accessibilityLabel = String(localized: "Stop Generating")
        stopButton.addAction(UIAction { [weak self] _ in self?.cancelOutput?() }, for: .touchUpInside)
        setModelName(nil)
        setVisible(true)
    }

    @objc dynamic func setModelName(_ name: String?) {
        updateControls { [self] in
            button.configuration?.title = name ?? String(localized: "Select Model")
            button.updateConfiguration()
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
            control.configuration?.title = current
            control.updateConfiguration()
            control.accessibilityLabel = label
            control.accessibilityValue = current
        }
        control.menu = UIMenu(children: options.map { option in
            UIAction(title: title(option), state: option == selected ? .on : .off) { _ in onSelect(option) }
        })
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
        let all = [button, effortButton, tierButton, stopButton]
        let spacing: CGFloat = 10
        let otherWidth = all.dropFirst().filter(\.isUserInteractionEnabled).reduce(CGFloat.zero) { $0 + $1.intrinsicContentSize.width + spacing }
        let modelWidth = min(button.intrinsicContentSize.width, max(44, bounds.width - otherWidth))
        var x = max(0, (bounds.width - modelWidth - otherWidth) / 2)
        for control in all {
            let width = control === button ? modelWidth : control.intrinsicContentSize.width
            control.frame = directionalFrame(CGRect(x: x, y: 0, width: width, height: control.intrinsicContentSize.height))
            if control.isUserInteractionEnabled {
                x += width + spacing
            }
        }
    }
}
