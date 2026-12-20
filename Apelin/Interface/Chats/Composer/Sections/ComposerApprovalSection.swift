import ApelinProtocol
import UIKit

final class ComposerApprovalSection: ComposerSectionView {
    var onDecision: ((ChatMessage, ApprovalDecision, _ alwaysAllowScreen: Bool) -> Void)?
    private var request: ChatMessage?
    @objc dynamic var isPresentingRequest: Bool {
        request != nil
    }

    private let titleLabel = ComposerApprovalSection.makeLabel(font: .preferredFont(forTextStyle: .headline), header: true)
    private let rootLabel = ComposerApprovalSection.makeLabel(String(localized: "Runs as root, with full control of this device"), font: UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .boldSystemFont(ofSize: 15)), color: .systemRed)
    @objc private dynamic var detailViews: [UIView] = []
    private let textScroll = UIScrollView()
    @objc private dynamic lazy var approveButton = makeActionButton(title: String(localized: "Approve"), filled: true, decision: .approve)
    @objc private dynamic lazy var denyButton = makeActionButton(title: String(localized: "Deny"), filled: false, decision: .deny)
    @objc private dynamic lazy var alwaysAllowScreenButton = makeAlwaysAllowScreenButton()
    private var permissionObserver: NSObjectProtocol?

    deinit {
        if let permissionObserver {
            NotificationCenter.default.removeObserver(permissionObserver)
        }
    }

    private func showsAlwaysAllowScreen(for message: ChatMessage?) -> Bool {
        guard let message else { return false }
        return message.isScreenControl && !message.runsAsRoot && AgentPermissions.mode != .confirm
    }

    private var showsAlwaysAllowScreen: Bool {
        showsAlwaysAllowScreen(for: request)
    }

    @objc override dynamic func initializeViews() {
        super.initializeViews()
        clipsToBounds = true
        textScroll.contentInsetAdjustmentBehavior = .never
        for label in [titleLabel, rootLabel] {
            label.contentMode = .topLeft
            textScroll.addSubview(label)
        }
        alwaysAllowScreenButton.isHidden = true
        [textScroll, denyButton, approveButton, alwaysAllowScreenButton].forEach(addSubview)
        alpha = 0
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        permissionObserver = NotificationCenter.default.addObserver(forName: .agentPermissionsChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.permissionsDidChange()
            }
        }
    }

    private func permissionsDidChange() {
        guard request != nil else { return }
        let wasShowingAlways = !alwaysAllowScreenButton.isHidden
        let nowShowingAlways = showsAlwaysAllowScreen
        guard wasShowingAlways != nowShowingAlways else { return }
        performAnimated { [self] in
            preferredHeight = layoutContent(revealAlwaysWithoutFrameAnimation: !wasShowingAlways && nowShowingAlways)
            superview?.setNeedsLayout()
        }
    }

    func show(_ message: ChatMessage?) {
        guard request != message else { return }
        let replacing = request != nil
        let wasShowingAlways = showsAlwaysAllowScreen
        let nowShowingAlways = showsAlwaysAllowScreen(for: message)
        if let message, !replacing {
            UIView.performWithoutAnimation {
                setText(of: message)
                alwaysAllowScreenButton.alpha = 1
                layoutContent(for: message)
            }
        }
        performAnimated { [self] in
            request = message
            if let message, replacing {
                [titleLabel, rootLabel].forEach { UIView.transition(with: $0, duration: 0.25, options: [.transitionCrossDissolve, .allowUserInteraction]) {} }
                setText(of: message)
            }
            let visible = message != nil
            alpha = visible ? 1 : 0
            isUserInteractionEnabled = visible
            accessibilityElementsHidden = !visible
            preferredHeight = visible ? layoutContent(revealAlwaysWithoutFrameAnimation: replacing && !wasShowingAlways && nowShowingAlways) : 0
            superview?.setNeedsLayout()
        }
    }

    private func makeActionButton(title: String, filled: Bool, decision: ApprovalDecision) -> UIButton {
        var config = filled ? UIButton.Configuration.filled() : .gray()
        if filled {
            config.baseBackgroundColor = .label
        }
        config.baseForegroundColor = filled ? .systemBackground : .label
        config.cornerStyle = .medium
        config.title = title
        config.titleLineBreakMode = .byTruncatingTail
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
            var out = $0
            out.font = .preferredFont(forTextStyle: .headline)
            return out
        }
        let button = UIButton(configuration: config)
        button.addAction(UIAction { [weak self] _ in
            guard let self, let request else { return }
            onDecision?(request, decision, false)
        }, for: .touchUpInside)
        return button
    }

    private func makeAlwaysAllowScreenButton() -> UIButton {
        var config = UIButton.Configuration.tinted()
        config.cornerStyle = .medium
        config.title = String(localized: "Always Allow Screen Control")
        config.titleLineBreakMode = .byTruncatingTail
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
            var out = $0
            out.font = .preferredFont(forTextStyle: .subheadline)
            return out
        }
        let button = UIButton(configuration: config)
        button.addAction(UIAction { [weak self] _ in
            guard let self, let request, showsAlwaysAllowScreen else { return }
            onDecision?(request, .approve, true)
        }, for: .touchUpInside)
        return button
    }

    @objc fileprivate dynamic static func makeLabel(_ text: String? = nil, font: UIFont, color: UIColor = .label, header: Bool = false) -> UILabel {
        let label = UILabel()
        label.text = text
        label.font = font
        label.adjustsFontForContentSizeCategory = true
        label.textColor = color
        label.numberOfLines = 0
        if header {
            label.accessibilityTraits.insert(.header)
        }
        return label
    }

    private func setText(of message: ChatMessage) {
        titleLabel.text = message.approvalTitle
        rootLabel.isHidden = !message.runsAsRoot
        detailViews.forEach { $0.removeFromSuperview() }
        detailViews = []
        let callout = UIFont.preferredFont(forTextStyle: .callout)
        let sections = message.approvalSections.isEmpty ? [ApprovalCardText.Section(text: message.approvalDetail)] : message.approvalSections
        for section in sections where !section.text.isEmpty {
            if section.isCode {
                detailViews.append(ApprovalCodeBlock(title: section.title, text: section.text))
            } else {
                if let title = section.title {
                    detailViews.append(Self.makeLabel(title, font: callout, color: .secondaryLabel, header: true))
                }
                detailViews.append(Self.makeLabel(section.text, font: callout, color: .secondaryLabel))
            }
        }
        detailViews.forEach(textScroll.addSubview)
        textScroll.contentOffset = .zero
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard request != nil else { return }
        preferredHeight = layoutContent()
    }

    @discardableResult
    private func layoutContent(for message: ChatMessage? = nil, revealAlwaysWithoutFrameAnimation: Bool = false) -> CGFloat {
        let target = message ?? request
        let width = max(1, bounds.width)
        let spacing = ChatMarkdownView.blockSpacing
        func fit(_ view: UIView, y: CGFloat) -> CGFloat {
            view.frame = CGRect(x: 0, y: y, width: width, height: ceil(view.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height))
            return view.frame.maxY
        }

        var bottom = fit(titleLabel, y: spacing)
        if !rootLabel.isHidden {
            bottom = fit(rootLabel, y: bottom + spacing / 2)
        }
        for (index, detail) in detailViews.enumerated() {
            let gap: CGFloat = index > 0 && (detailViews[index - 1] as? UILabel)?.accessibilityTraits.contains(.header) == true ? 6 : 14
            bottom = fit(detail, y: bottom + gap)
        }

        textScroll.contentSize = CGSize(width: width, height: bottom)
        textScroll.frame = CGRect(x: 0, y: 0, width: width, height: min(bottom, (window?.bounds.height ?? .greatestFiniteMagnitude) / 2))

        let buttonWidth = (width - spacing) / 2
        let actionY = textScroll.frame.maxY + spacing
        let buttonHeight = max(44, ceil(UIFont.preferredFont(forTextStyle: .headline).lineHeight + 22))
        let row = CGRect(x: 0, y: actionY, width: width, height: buttonHeight)
        denyButton.frame = directionalFrame(CGRect(x: 0, y: actionY, width: buttonWidth, height: buttonHeight), across: row)
        approveButton.frame = directionalFrame(CGRect(x: buttonWidth + spacing, y: actionY, width: buttonWidth, height: buttonHeight), across: row)
        let showsAlways = showsAlwaysAllowScreen(for: target)
        if showsAlways {
            let alwaysHeight = max(44, ceil(UIFont.preferredFont(forTextStyle: .subheadline).lineHeight + 18))
            let targetFrame = CGRect(x: 0, y: approveButton.frame.maxY + 8, width: width, height: alwaysHeight)
            if revealAlwaysWithoutFrameAnimation {
                UIView.performWithoutAnimation {
                    alwaysAllowScreenButton.isHidden = false
                    alwaysAllowScreenButton.frame = targetFrame
                    alwaysAllowScreenButton.alpha = 0
                }
                alwaysAllowScreenButton.alpha = 1
            } else {
                alwaysAllowScreenButton.isHidden = false
                alwaysAllowScreenButton.frame = targetFrame
                alwaysAllowScreenButton.alpha = 1
            }
            return targetFrame.maxY + spacing
        }
        alwaysAllowScreenButton.isHidden = true
        return approveButton.frame.maxY + spacing
    }
}

private final class ApprovalCodeBlock: UIView {
    private let caption: UILabel
    private let code = UITextView()

    init(title: String?, text: String) {
        caption = ComposerApprovalSection.makeLabel(title?.uppercased(with: .current), font: UIFontMetrics(forTextStyle: .footnote).scaledFont(for: .systemFont(ofSize: 13, weight: .semibold)), color: .secondaryLabel, header: true)
        super.init(frame: .zero)
        backgroundColor = .tertiarySystemFill
        layer.cornerRadius = 10
        layer.cornerCurve = .continuous
        clipsToBounds = true
        caption.isHidden = title == nil
        code.text = text
        code.font = UIFontMetrics(forTextStyle: .body).scaledFont(for: .monospacedSystemFont(ofSize: 17, weight: .regular))
        code.adjustsFontForContentSizeCategory = true
        code.textColor = .label
        code.backgroundColor = .clear
        code.isEditable = false
        code.isScrollEnabled = false
        code.textContainer.lineFragmentPadding = 0
        code.textContainer.lineBreakMode = .byCharWrapping
        code.textContainerInset = UIEdgeInsets(top: title == nil ? 14 : 8, left: 12, bottom: 14, right: 12)
        code.accessibilityLabel = title
        [caption, code].forEach(addSubview)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(title:text:)")
    }

    @objc private dynamic func captionHeight(for width: CGFloat) -> CGFloat {
        caption.isHidden ? 0 : ceil(caption.sizeThatFits(CGSize(width: max(1, width - 24), height: .greatestFiniteMagnitude)).height) + 12
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        CGSize(width: size.width, height: captionHeight(for: size.width) + ceil(code.sizeThatFits(CGSize(width: size.width, height: .greatestFiniteMagnitude)).height))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let headerHeight = captionHeight(for: bounds.width)
        caption.frame = CGRect(x: 12, y: 12, width: max(0, bounds.width - 24), height: max(0, headerHeight - 12))
        code.frame = CGRect(x: 0, y: headerHeight, width: bounds.width, height: max(0, bounds.height - headerHeight))
    }
}
