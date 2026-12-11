import UIKit

final class ComposerControlPanel: ComposerSectionView {
    var onImport: ((ComposerImportAction) -> Void)?
    @objc dynamic var onOpenChanged: ((Bool) -> Void)?

    @objc private(set) dynamic var isOpen = false {
        didSet {
            guard isOpen != oldValue else { return }
            accessibilityElementsHidden = !isOpen
            buttons.forEach { $0.handOver(visible: isOpen) }
            preferredHeight = isOpen ? buttonHeight : 0
            setNeedsLayout()
            onOpenChanged?(isOpen)
        }
    }

    @objc private dynamic lazy var buttons: [UIButton] = [
        ComposerButton.tile(title: String(localized: "Camera"), icon: "ComposerCamera") { [weak self] in self?.onImport?(.camera) },
        ComposerButton.tile(title: String(localized: "Photo"), icon: "ComposerPhoto") { [weak self] in self?.onImport?(.photos) },
        ComposerButton.tile(title: String(localized: "File"), icon: "ComposerFile") { [weak self] in self?.onImport?(.files) },
        ComposerButton.tile(title: String(localized: "Web"), icon: "ComposerWeb") { [weak self] in self?.onImport?(.web) },
    ]

    @objc override dynamic func initializeViews() {
        super.initializeViews()
        accessibilityElementsHidden = true
        for button in buttons {
            button.alpha = 0
            addSubview(button)
        }
    }

    @objc private dynamic var buttonHeight: CGFloat {
        max(100, UIFont.preferredFont(forTextStyle: .footnote).lineHeight + 76)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let spacing: CGFloat = 10
        let width = (bounds.width - spacing * CGFloat(buttons.count - 1)) / CGFloat(buttons.count)
        for (index, button) in buttons.enumerated() {
            button.frame = directionalFrame(CGRect(x: CGFloat(index) * (width + spacing), y: 0, width: width, height: buttonHeight))
        }
    }

    @objc dynamic func toggle() {
        doWithAnimation { [self] in isOpen.toggle() }
    }

    @objc dynamic func close() {
        guard isOpen else { return }
        toggle()
    }
}
