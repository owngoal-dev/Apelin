// Copyright (c) 2026 OwnGoal Studio. MIT; see LICENSE beside this file.
// Copied from Xrash WelcomeNotificationsController; text and permission callbacks adapted.
import AlertController
import SnapKit
import Then
import UIKit
import UserNotifications

final class WelcomeNotificationsPage: UIViewController {
    private let flow: WelcomeFlow
    @objc private dynamic var authorization: UNAuthorizationStatus = .notDetermined
    private var request: Task<Void, Never>?
    deinit {
        request?.cancel()
        NotificationCenter.default.removeObserver(self)
    }

    @objc private dynamic lazy var actionBar = WelcomeActionBar(
        title: String(localized: "Turn On Notifications"), secondaryTitle: String(localized: "Not Now"),
        action: { [weak self] in self?.turnOn() }, secondaryAction: { [weak self] in self?.flow.showCaution() },
    )

    init(flow: WelcomeFlow) {
        self.flow = flow
        super.init(nibName: nil, bundle: nil)
        navigationItem.largeTitleDisplayMode = .never
    }

    @available(*, unavailable) required init?(coder _: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        view.tintColor = WelcomeFlow.accent
        let heading = UILabel.styled(String(localized: "Notifications"), font: .systemFont(ofSize: 32, weight: .bold), lines: 1).then {
            $0.adjustsFontSizeToFitWidth = true
            $0.minimumScaleFactor = 0.7
        }
        let intro = UILabel.styled(String(localized: "Allow notifications from Apelin. You can change permission in Settings at any time."), color: .secondaryLabel)
        let rule = UIView().then { $0.backgroundColor = .separator }
        rule.snp.makeConstraints { $0.height.equalTo(0.5) }
        let stack = UIStackView.make([heading, intro, rule, Self.noticePreview()], spacing: 24).then { $0.setCustomSpacing(8, after: heading) }
        WelcomeFlow.installScrollPage(in: view, stack: stack, actionBar: actionBar, insets: UIEdgeInsets(top: 92, left: 24, bottom: 28, right: 24), bottomGap: 8, hideTopEdgeEffect: true)
        NotificationCenter.default.addObserver(self, selector: #selector(refreshAuthorization), name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        navigationController?.view.tintColor = WelcomeFlow.accent
        navigationController?.isModalInPresentation = true
        refreshAuthorization()
    }

    override var keyCommands: [UIKeyCommand]? {
        [UIKeyCommand(input: "\r", modifierFlags: [], action: #selector(activatePrimaryButton))]
    }

    @objc private dynamic func activatePrimaryButton() {
        actionBar.activate()
    }

    @objc private dynamic func refreshAuthorization() {
        guard actionBar.isEnabled else { return }
        request?.cancel()
        request = Task { [weak self] in
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            guard !Task.isCancelled, let self else { return }
            authorization = settings.authorizationStatus
            actionBar.title = switch authorization {
            case .authorized, .provisional, .ephemeral: String(localized: "Continue")
            case .denied: String(localized: "Open Settings")
            default: String(localized: "Turn On Notifications")
            }
        }
    }

    @objc private dynamic func turnOn() {
        switch authorization {
        case .authorized, .provisional, .ephemeral: flow.showCaution()
        case .denied:
            if let url = URL(string: UIApplication.openSettingsURLString) {
                UIApplication.shared.open(url)
            }
        default:
            actionBar.isEnabled = false
            request = Task { [weak self] in
                guard let self else { return }
                defer { actionBar.isEnabled = true }
                do {
                    _ = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
                    if !Task.isCancelled {
                        flow.showCaution()
                    }
                } catch { presentNotice(title: "Notifications Unavailable", message: error.readableMessage) }
            }
        }
    }

    @objc private dynamic static func noticePreview() -> UIView {
        let card = UIView().then {
            $0.backgroundColor = .secondarySystemBackground
            $0.layer.cornerRadius = 22
            $0.layer.cornerCurve = .continuous
            $0.isAccessibilityElement = false
        }
        let icon = UIImageView(image: AlertControllerConfiguration.alertImage).then {
            $0.contentMode = .scaleAspectFill
            $0.layer.cornerRadius = 9
            $0.layer.cornerCurve = .continuous
            $0.clipsToBounds = true
        }
        let title = UILabel.styled("Apelin", font: WelcomeFlow.featureTitleFont, lines: 1)
        let time = UILabel.styled(DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .short), style: .footnote, color: .secondaryLabel, lines: 1).then {
            $0.setContentHuggingPriority(.required, for: .horizontal)
            $0.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        let body = UILabel.styled(String(localized: "Notifications from Apelin will appear here."), style: .footnote, lines: 1).then { $0.lineBreakMode = .byTruncatingTail }
        let words = UIStackView.make([UIStackView.make([title, time], axis: .horizontal, spacing: 8, alignment: .firstBaseline), body], spacing: 2)
        let content = UIStackView.make([icon, words], axis: .horizontal, spacing: 12, alignment: .center)
        card.addSubview(content)
        icon.snp.makeConstraints { $0.size.equalTo(38) }
        content.snp.makeConstraints { $0.edges.equalToSuperview().inset(14) }
        return card
    }
}
