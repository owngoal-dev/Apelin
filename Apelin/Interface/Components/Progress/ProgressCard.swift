import SnapKit
import Then
import UIKit

@MainActor
enum ProgressCard {
    struct Status {
        var subtitle: String
        var fraction: Double?
        var count: String?
    }

    static let revealDelay: TimeInterval = 0.35

    static func run<T>(
        title: String, message: String, cancellable: Bool, from presenter: UIViewController,
        operation: @escaping @MainActor (_ update: @escaping @MainActor (Status) -> Void) async throws -> T,
    ) async throws -> T {
        let card = ProgressCardController(title: title, status: Status(subtitle: message), cancellable: cancellable)
        let work = Task { @MainActor [weak card] in try await operation { [weak card] in card?.status = $0 } }
        card.onCancel = { work.cancel() }
        card.present(after: revealDelay, from: presenter)
        let result = await withTaskCancellationHandler { await work.result } onCancel: { work.cancel() }
        await card.finish()
        return try result.get()
    }
}

private final class ProgressCardController: UIViewController {
    var status: ProgressCard.Status {
        didSet { update() }
    }

    @objc dynamic var onCancel: () -> Void = {}
    private let cancellable: Bool
    private var revealTask: Task<Void, Never>?
    @objc private dynamic var isShown = false
    @objc private dynamic var isClosing = false
    private var dismissed: CheckedContinuation<Void, Never>?

    private let subtitleLabel = UILabel()
    private let countLabel = UILabel()
    private let bar = UIProgressView()
    private let spinner = UIActivityIndicatorView(style: .medium).then { $0.hidesWhenStopped = true }
    private let separator = UIView()
    private let cancelButton = UIButton(type: .system)

    init(title: String, status: ProgressCard.Status, cancellable: Bool) {
        self.status = status
        self.cancellable = cancellable
        super.init(nibName: nil, bundle: nil)
        self.title = title
        modalPresentationStyle = .overFullScreen
        modalTransitionStyle = .crossDissolve
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(title:status:cancellable:)")
    }

    @objc dynamic func present(after delay: TimeInterval, from presenter: UIViewController) {
        revealTask = Task { @MainActor [weak self, weak presenter] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self, let presenter, presenter.viewIfLoaded?.window != nil,
                  presenter.presentedViewController == nil, !presenter.isBeingDismissed else { return }
            presenter.present(self, animated: true)
            isShown = presentingViewController != nil
        }
    }

    func finish() async {
        revealTask?.cancel()
        guard isShown else { return }
        await withCheckedContinuation {
            dismissed = $0
            close()
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        isShown = false
        dismissed?.resume()
        dismissed = nil
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor.black.withAlphaComponent(0.35)
        view.accessibilityViewIsModal = true

        let card = UIView().then {
            $0.backgroundColor = UIColor.systemBackground.withAlphaComponent(0.5)
            $0.layer.cornerRadius = 20
            $0.layer.cornerCurve = .continuous
            $0.clipsToBounds = true
        }
        view.addSubview(card)
        card.snp.makeConstraints {
            $0.center.equalTo(view.safeAreaLayoutGuide)
            $0.width.equalTo(300).priority(.high)
            $0.width.lessThanOrEqualTo(view.safeAreaLayoutGuide).offset(-48)
            $0.height.lessThanOrEqualTo(view.safeAreaLayoutGuide).offset(-48)
        }

        let material = UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterial))
        card.addSubview(material)
        material.snp.makeConstraints { $0.edges.equalToSuperview() }

        let accent = AppAccent.color(glass: .systemBlue)
        let accentForeground = AppAccent.foreground(glass: .white)

        let boldFont = UIFontMetrics(forTextStyle: .body).scaledFont(for: .systemFont(ofSize: 17, weight: .semibold))
        let artwork = UIImageView(image: UIImage(named: "AppIconMark")).then {
            $0.contentMode = .scaleAspectFill
            $0.layer.cornerRadius = 12
            $0.layer.cornerCurve = .continuous
            $0.clipsToBounds = true
            $0.isAccessibilityElement = false
            $0.snp.makeConstraints { $0.size.equalTo(64) }
        }
        let titleLabel = UILabel().then { $0.text = title; $0.accessibilityTraits = .header }
        for label in [titleLabel, subtitleLabel, countLabel] {
            label.font = label === titleLabel ? boldFont : .preferredFont(forTextStyle: .footnote)
            label.adjustsFontForContentSizeCategory = true
            label.textAlignment = .center
            label.textColor = label === countLabel ? .secondaryLabel : .label
            label.numberOfLines = label === subtitleLabel ? 2 : 0
        }
        subtitleLabel.lineBreakMode = .byTruncatingMiddle

        bar.progressTintColor = accent
        let gauge = UIView()
        [bar, spinner].forEach(gauge.addSubview)
        gauge.snp.makeConstraints { $0.height.equalTo(24) }
        bar.snp.makeConstraints { $0.leading.trailing.centerY.equalToSuperview() }
        spinner.snp.makeConstraints { $0.center.equalToSuperview() }

        separator.backgroundColor = .separator
        separator.snp.makeConstraints { $0.height.equalTo(1 / max(traitCollection.displayScale, 1)) }

        var button = UIButton.Configuration.plain()
        button.title = String(localized: "Cancel")
        button.baseForegroundColor = accentForeground
        button.background.backgroundColor = accent
        button.background.cornerRadius = 12
        button.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8)
        button.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { $0.merging(AttributeContainer([.font: boldFont])) }
        cancelButton.configuration = button
        cancelButton.configurationUpdateHandler = { $0.alpha = $0.isEnabled ? 1 : 0.4 }
        cancelButton.isEnabled = cancellable
        cancelButton.addAction(UIAction { [weak self] _ in
            guard let self, cancellable else { return }
            onCancel()
            close()
        }, for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [artwork, titleLabel, subtitleLabel, separator, gauge, countLabel, cancelButton]).then {
            $0.axis = .vertical
            $0.alignment = .center
            $0.spacing = 16
            $0.setCustomSpacing(8, after: gauge)
        }
        let scroll = UIScrollView()
        card.addSubview(scroll)
        scroll.addSubview(stack)
        scroll.snp.makeConstraints { $0.edges.equalToSuperview() }
        stack.snp.makeConstraints { $0.edges.equalTo(scroll.contentLayoutGuide).inset(16); $0.width.equalTo(scroll.frameLayoutGuide).offset(-32) }
        card.snp.makeConstraints { $0.height.equalTo(stack).offset(32).priority(.high) }
        for child in stack.arrangedSubviews where child !== artwork {
            child.snp.makeConstraints { $0.width.equalTo(stack) }
        }
        update()
    }

    @objc private dynamic func update() {
        guard isViewLoaded, !isClosing else { return }
        subtitleLabel.text = status.subtitle.isEmpty ? String(localized: "Preparing…") : status.subtitle
        let hasFraction = status.fraction != nil
        if let fraction = status.fraction {
            bar.setProgress(Float(fraction), animated: view.window != nil && !UIAccessibility.isReduceMotionEnabled)
        }
        bar.isHidden = !hasFraction
        separator.isHidden = !hasFraction
        hasFraction ? spinner.stopAnimating() : spinner.startAnimating()
        countLabel.text = status.count
        countLabel.isHidden = status.count?.isEmpty != false
    }

    @objc private dynamic func close() {
        guard !isClosing, presentingViewController != nil else { return }
        isClosing = true
        cancelButton.isEnabled = false
        dismiss(animated: true)
    }
}
