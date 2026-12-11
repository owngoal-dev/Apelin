// Adapted from Irisin's welcome navigation and Xrash's notification step.
// Copyright (c) 2026 OwnGoal Studio. MIT; see LICENSE beside this file.
import SnapKit
import UIKit

@MainActor
final class WelcomeFlow {
    static let accent = AppAccent.color(glass: UIColor(light: UIColor(hex: 0x278EFF), dark: UIColor(hex: 0x58A6FF)))
    static let accentForeground = AppAccent.foreground(glass: .white)
    static var groupedBackground: UIColor {
        UIColor(light: .systemGroupedBackground, dark: UIColor(hex: 0x111111))
    }

    static var featureTitleFont: UIFont {
        let font = UIFont.preferredFont(forTextStyle: .subheadline)
        return UIFont(descriptor: font.fontDescriptor.withSymbolicTraits(.traitBold) ?? font.fontDescriptor, size: 0)
    }

    private static let seenKey = "onboarding.seenVersion"
    @objc dynamic static var shouldPresent: Bool {
        UserDefaults.standard.integer(forKey: seenKey) < 1
    }

    @objc private dynamic weak var navigation: UINavigationController?
    @objc private dynamic var finished = false
    private let onFinish: (ProjectSummary?) -> Void
    var project: ProjectSummary?
    @objc dynamic var projectTemplateID: String?

    private init(onFinish: @escaping (ProjectSummary?) -> Void) {
        self.onFinish = onFinish
    }

    static func present(from presenter: UIViewController, onFinish: @escaping (ProjectSummary?) -> Void) {
        let flow = WelcomeFlow(onFinish: onFinish)
        let navigation = UINavigationController(rootViewController: WelcomeController(flow: flow))
        navigation.isModalInPresentation = true
        navigation.navigationBar.prefersLargeTitles = true
        navigation.view.backgroundColor = .systemBackground
        navigation.view.tintColor = accent
        navigation.navigationBar.tintColor = accent
        navigation.modalTransitionStyle = .coverVertical
        navigation.modalPresentationStyle = .formSheet
        navigation.preferredContentSize = CGSize(width: 520, height: 620)
        navigation.viewControllers.first?.navigationItem.largeTitleDisplayMode = .never
        flow.navigation = navigation
        presenter.present(navigation, animated: true)
    }

    @objc dynamic func showEnvironment() {
        push(WelcomeEnvironmentPage(flow: self))
    }

    @objc dynamic func showProviders() {
        push(WelcomeProvidersPage(flow: self))
    }

    @objc dynamic func showGitHub() {
        push(WelcomeGitHubPage(flow: self))
    }

    @objc dynamic func showProject() {
        push(WelcomeProjectPage(flow: self))
    }

    @objc dynamic func showNotifications() {
        push(WelcomeNotificationsPage(flow: self))
    }

    @objc dynamic func showCaution() {
        push(WelcomeCautionController(flow: self))
    }

    @objc private dynamic func push(_ page: UIViewController) {
        navigation?.pushViewController(page, animated: !UIAccessibility.isReduceMotionEnabled)
    }

    @objc dynamic func finish() {
        guard !finished else { return }
        finished = true
        if Self.shouldPresent {
            UserDefaults.standard.set(1, forKey: Self.seenKey)
        }
        onFinish(project)
        navigation?.dismiss(animated: !UIAccessibility.isReduceMotionEnabled)
    }

    static func installScrollPage(
        in view: UIView, stack: UIStackView, actionBar: WelcomeActionBar, insets: UIEdgeInsets,
        bottomGap: CGFloat = 0, adjustsContentInset: Bool = false, useLayoutMargins: Bool = false, hideTopEdgeEffect: Bool = false,
    ) {
        let scrollView = UIScrollView()
        scrollView.alwaysBounceVertical = true
        if !adjustsContentInset {
            scrollView.contentInsetAdjustmentBehavior = .never
        }
        if hideTopEdgeEffect, #available(iOS 26.0, *) {
            scrollView.topEdgeEffect.isHidden = true
        }
        let contentView = UIView()
        view.addSubview(scrollView)
        scrollView.addSubview(contentView)
        contentView.addSubview(stack)
        view.addSubview(actionBar)
        scrollView.snp.makeConstraints {
            $0.top.equalToSuperview()
            if useLayoutMargins {
                $0.leading.trailing.equalToSuperview()
            } else {
                $0.leading.trailing.equalTo(view.safeAreaLayoutGuide)
            }
            $0.bottom.equalTo(actionBar.snp.top).offset(-bottomGap)
        }
        contentView.snp.makeConstraints {
            $0.edges.equalToSuperview()
            $0.width.equalTo(scrollView)
        }
        stack.snp.makeConstraints {
            $0.top.equalToSuperview().inset(insets.top)
            $0.bottom.equalToSuperview().inset(insets.bottom)
            if useLayoutMargins {
                $0.leading.trailing.equalTo(view.layoutMarginsGuide)
            } else {
                $0.leading.equalToSuperview().inset(insets.left)
                $0.trailing.equalToSuperview().inset(insets.right)
            }
        }
        actionBar.snp.makeConstraints { $0.leading.trailing.bottom.equalToSuperview() }
    }
}
