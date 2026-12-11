// Copyright (c) 2026 OwnGoal Studio. MIT; see LICENSE beside this file.
// Table/action-bar layout copied from Irisin's WelcomeRepositoriesController.
import ApelinCore
import ApelinProtocol
import SnapKit
import Then
import UIKit

final class WelcomeEnvironmentPage: WelcomeListPage {
    private enum Primary { case install, next, retry }

    private var recommendation: WelcomeEnvironmentRecommendation?
    private var introduction = WelcomeEnvironmentIntroduction.recommendation
    private var operation: Task<Void, Never>?
    @objc private dynamic var activeInstallation = false
    @objc private dynamic var installing = false
    @objc private dynamic var resolving = true
    @objc private dynamic var failed = false
    @objc private dynamic var statusText: String?
    private let toolchainRow = WelcomeToolRow()
    private let sdkRow = WelcomeToolRow()

    deinit { operation?.cancel() }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Build Tools")
        formList.rowHeight = { $0 == "intro" ? UITableView.automaticDimension : UIFontMetrics(forTextStyle: .body).scaledValue(for: 65) }
        next { [weak self] in self?.performPrimary() }
        updateRows()
        reloadRecommendation()
    }

    @objc private dynamic func reloadRecommendation() {
        operation?.cancel()
        formList.dataSource.beginLoad()
        resolving = true
        failed = false
        activeInstallation = false
        statusText = nil
        updateRows()
        operation = Task { [weak self] in
            do {
                async let catalog = ApelinService.app.toolchainCatalog()
                async let toolchains = ApelinService.app.toolchainStatus()
                async let sdks = ApelinService.app.sdkList(includeSources: true, readSources: true)
                let (catalogRes, toolchainRes, sdkRes) = try await (catalog, toolchains, sdks)
                guard !Task.isCancelled, let self else { return }
                resolving = false
                recommendation = WelcomeEnvironmentRecommendation.resolve(catalog: catalogRes.products, status: toolchainRes, sdks: sdkRes)
                activeInstallation = !toolchainRes.activeTasks.isEmpty || !sdkRes.activeTasks.isEmpty
                introduction = WelcomeEnvironmentIntroduction(catalog: catalogRes.products)
                if recommendation == nil {
                    statusText = String(localized: "No compatible versions are available. You can set up build tools later in Settings.")
                } else if activeInstallation {
                    statusText = String(localized: "An installation is in progress. Check Settings for details.")
                }
                updateRows()
            } catch {
                guard !Task.isCancelled, let self else { return }
                resolving = false
                failed = true
                recommendation = nil
                introduction = .recommendation
                statusText = String(localized: "Unable to load recommendations. Tap “Retry” or continue to set up later.")
                updateRows()
            }
        }
    }

    @objc private dynamic func updateRows() {
        let toolTitle = recommendation.map { String(localized: "Command Line Tools \($0.toolchain.version)") } ?? String(localized: "Command Line Tools")
        let sdkTitle = recommendation.map { String(localized: "iOS SDK \($0.sdk.version)") } ?? String(localized: "iOS SDK")
        let loadingDetail = String(localized: "Finding a compatible version…")
        let languages = recommendation?.includesSwift == true ? String(localized: "Swift, Objective-C, C and C++") : String(localized: "Objective-C, C and C++")
        let sdkDetail = resolving ? loadingDetail
            : recommendation == nil ? (statusText ?? loadingDetail)
            : (recommendation?.sdk.installed == true ? String(localized: "Installed") : String(localized: "Ready to download"))
        toolchainRow.configure(title: toolTitle, detail: resolving ? loadingDetail : statusText ?? languages, loading: resolving, installed: recommendation?.installedToolchain != nil)
        sdkRow.configure(title: sdkTitle, detail: sdkDetail, loading: resolving, installed: recommendation?.sdk.installed == true)

        let introText = switch introduction {
        case let .refusal(reason): String(localized: String.LocalizationValue(reason))
        case .recommendation: String(localized: "A compatible toolchain and iOS SDK, selected for this device. You can also install them later in Settings.")
        }
        let showNotice: (() -> Void)? = (!resolving && !installing && statusText != nil) ? { [weak self] in
            if let self, let statusText {
                presentNotice(title: "Build Tools", message: statusText)
            }
        } : nil
        var sections = [Self.introSection(introText)]
        if case .recommendation = introduction {
            sections.append(FormSection("recommended", header: String(localized: "Recommended"), rows: [
                .view("toolchain", cell: toolchainRow, onSelect: showNotice),
                .view("sdk", cell: sdkRow, onSelect: showNotice),
            ]))
        }
        apply(sections)

        let primary = primary
        actionBar.title = switch primary {
        case .install: String(localized: "Install")
        case .next: String(localized: "Next")
        case .retry: String(localized: "Retry")
        }
        actionBar.isEnabled = !resolving && !installing
        actionBar.isSecondaryHidden = primary == .next
    }

    @objc override dynamic var secondaryTitle: String? {
        String(localized: "Not Now")
    }

    @objc override dynamic func secondaryAction() {
        flow.showProviders()
    }

    private var primary: Primary {
        if failed {
            return .retry
        }
        if resolving || installing {
            return .install
        }
        return (recommendation != nil && !activeInstallation && recommendation?.isInstalled == false) ? .install : .next
    }

    @objc private dynamic func performPrimary() {
        switch primary {
        case .install: install()
        case .retry: reloadRecommendation()
        case .next: flow.showProviders()
        }
    }

    @objc private dynamic func install() {
        guard let recommendation, !activeInstallation, !installing else { return }
        installing = true
        updateRows()
        operation = Task { [weak self] in
            guard let self else { return }
            do {
                let page: EnvironmentTaskController
                if recommendation.installedToolchain == nil {
                    let handle = try await ApelinService.app.toolchainSetup(.init(
                        source: .appleCatalog(productID: recommendation.toolchain.productID),
                        components: recommendation.includesSwift ? [.c, .swift] : [.c],
                    ))
                    page = EnvironmentTaskController(handle: handle, work: .toolchainSetup, title: String(localized: "Setting Up Toolchain"), doneTitle: String(localized: "Toolchain Ready"))
                } else if let source = recommendation.sdk.source {
                    let handle = try await ApelinService.app.sdkImport(source)
                    page = EnvironmentTaskController(handle: handle, work: .sdkImport, title: String(localized: "Importing SDK"), doneTitle: String(localized: "SDK Imported"))
                } else {
                    installing = false
                    reloadRecommendation()
                    return
                }
                installing = false
                page.onFinish = { [weak self] in
                    NotificationCenter.default.post(name: TransferOpener.environmentChanged, object: nil)
                    self?.reloadRecommendation()
                }
                presentAsFormSheet(SheetNavigationController(rootViewController: page))
                reloadRecommendation()
            } catch {
                guard !Task.isCancelled else { return }
                installing = false
                failed = true
                self.recommendation = nil
                statusText = error.readableMessage
                updateRows()
            }
        }
    }
}

private final class WelcomeToolRow: UITableViewCell {
    private let titleLabel = UILabel.styled(lines: 1)
    private let detailLabel = UILabel.styled(color: .secondaryLabel, lines: 1)
    private let statusImage = UIImageView().then {
        $0.contentMode = .scaleAspectFit
        $0.tintColor = WelcomeFlow.accent
    }

    private lazy var words = UIStackView.make([titleLabel, detailLabel], spacing: 2)
    private let shimmer = ShimmerLayer()
    @objc private dynamic var loading = false

    init() {
        super.init(style: .default, reuseIdentifier: nil)
        selectionStyle = .none
        isAccessibilityElement = true
        contentView.addSubview(words)
        contentView.addSubview(statusImage)
        words.snp.makeConstraints {
            $0.leading.equalTo(contentView.layoutMarginsGuide)
            $0.trailing.equalTo(statusImage.snp.leading).offset(-12)
            $0.centerY.equalToSuperview()
        }
        statusImage.snp.makeConstraints {
            $0.size.equalTo(20)
            $0.trailing.equalTo(contentView.layoutMarginsGuide)
            $0.centerY.equalToSuperview()
        }
        NotificationCenter.default.addObserver(self, selector: #selector(updateShimmer), name: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil)
    }

    @available(*, unavailable) required init?(coder _: NSCoder) {
        fatalError("Use init()")
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    @objc dynamic func configure(title: String, detail: String, loading: Bool, installed: Bool) {
        titleLabel.text = title
        detailLabel.text = detail
        self.loading = loading
        statusImage.image = installed ? UIImage(systemName: "checkmark") : nil
        accessibilityLabel = title
        let state = installed ? String(localized: "Installed") : ""
        accessibilityValue = [detail, state == detail ? "" : state].filter { !$0.isEmpty }.joined(separator: ", ")
        updateShimmer()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateShimmer()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if words.layer.mask === shimmer {
            shimmer.fit(width: words.bounds.width, in: words.bounds, rightToLeft: words.laysOutRightToLeft)
        }
    }

    @objc private dynamic func updateShimmer() {
        shimmer.stop()
        guard loading, window != nil, !UIAccessibility.isReduceMotionEnabled else { words.layer.mask = nil; return }
        words.layer.mask = shimmer
        shimmer.fit(width: words.bounds.width, in: words.bounds, rightToLeft: words.laysOutRightToLeft)
        shimmer.start()
    }
}
