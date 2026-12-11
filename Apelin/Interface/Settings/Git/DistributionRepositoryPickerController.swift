import ApelinProtocol
import SnapKit
import Then
import UIKit

final class DistributionRepositoryPickerController: FormTableController {
    private let onPick: (DistributionRepositoryCandidate) -> Void
    private var loader: Task<Void, Never>?

    init(onPick: @escaping (DistributionRepositoryCandidate) -> Void) {
        self.onPick = onPick
        super.init()
    }

    deinit { loader?.cancel() }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Link Repository")
        navigationItem.largeTitleDisplayMode = .never
        tableView.register(RepositoryCandidateCell.self, forCellReuseIdentifier: "repo.candidate")
        apply([section(rows: [.waiting()])])
        reloadCandidates()
    }

    private func section(rows: [FormRow]) -> FormSection {
        FormSection("repos", footer: String(localized: "Choose the repository your packages go to. Apelin adds what the package index needs and leaves everything else as it is."), rows: rows)
    }

    @objc private dynamic func reloadCandidates() {
        loader?.cancel()
        formDataSource.beginLoad()
        loader = Task { [weak self] in
            let rows: [FormRow]
            do {
                let list = try await ApelinService.app.distributionRepositoryList(repositories: true)
                rows = list.repositories.isEmpty
                    ? [.value("empty", title: String(localized: "This account has no repositories of its own."), style: .plain, textColor: .secondaryLabel)]
                    : list.repositories.map { candidate in
                        .custom("repo.\(candidate.fullName)", reuseID: "repo.candidate", tag: candidate, selectable: true, onSelect: { [weak self] in self?.onPick(candidate) }) { cell in
                            (cell as? RepositoryCandidateCell)?.configure(candidate)
                        }
                    }
            } catch {
                rows = [.value("unavailable", title: String(localized: "Repositories Unavailable"), detail: error.readableMessage, style: .stacked, detailColor: .secondaryLabel)]
            }
            if !Task.isCancelled, let self {
                apply([section(rows: rows)])
            }
        }
    }
}

private final class RepositoryCandidateCell: UITableViewCell {
    private let titleLabel = UILabel.styled(font: UIListContentConfiguration.explanatoryCell().textProperties.font, lines: 1)
    private let subtitleLabel = UILabel.styled(font: UIListContentConfiguration.explanatoryCell().secondaryTextProperties.font, color: .secondaryLabel, lines: 2)
    private let badges = UIStackView().then { $0.spacing = 8 }
    private let badgeContainer = UIView()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        accessoryType = .disclosureIndicator
        isAccessibilityElement = true
        accessibilityTraits = .button
        titleLabel.setContentHuggingPriority(.required, for: .vertical)
        subtitleLabel.setContentHuggingPriority(.required, for: .vertical)
        badgeContainer.addSubview(badges)
        badges.snp.makeConstraints {
            $0.leading.top.bottom.equalToSuperview()
            $0.trailing.lessThanOrEqualToSuperview()
        }
        let stack = UIStackView.make([titleLabel, subtitleLabel, badgeContainer], spacing: 8).then {
            $0.setCustomSpacing(UIListContentConfiguration.explanatoryCell().textToSecondaryTextVerticalPadding, after: titleLabel)
        }
        contentView.addSubview(stack)
        stack.snp.makeConstraints { $0.edges.equalTo(contentView.layoutMarginsGuide) }
        updateBadgeLayout()
    }

    @available(*, unavailable) required init?(coder _: NSCoder) {
        fatalError("Use init(style:reuseIdentifier:)")
    }

    func configure(_ candidate: DistributionRepositoryCandidate) {
        titleLabel.text = candidate.fullName
        let description = candidate.description?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        subtitleLabel.text = description
        subtitleLabel.isHidden = description.isEmpty
        badges.arrangedSubviews.forEach { $0.removeFromSuperview() }
        var states: [String] = []
        if candidate.isPrivate {
            let text = String(localized: "Private")
            badges.addArrangedSubview(Self.badge(text, color: .systemPurple))
            states.append(text)
        }
        if candidate.hasPages {
            badges.addArrangedSubview(Self.badge(String(localized: "GitHub Pages"), color: .systemBlue))
            states.append(String(localized: "Has GitHub Pages"))
        }
        badgeContainer.isHidden = states.isEmpty
        accessibilityLabel = candidate.fullName
        accessibilityValue = ((description.isEmpty ? [] : [description]) + states).joined(separator: "\n")
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        updateBadgeLayout()
    }

    @objc private dynamic func updateBadgeLayout() {
        let stacked = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        badges.axis = stacked ? .vertical : .horizontal
        badges.alignment = stacked ? .leading : .center
    }

    @objc private dynamic static func badge(_ text: String, color: UIColor) -> UIView {
        var config = UIButton.Configuration.filled()
        config.title = text
        config.baseForegroundColor = color
        config.baseBackgroundColor = color.withAlphaComponent(0.12)
        config.cornerStyle = .capsule
        config.contentInsets = NSDirectionalEdgeInsets(top: 3, leading: 8, bottom: 3, trailing: 8)
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
            var out = $0
            out.font = UIFontMetrics(forTextStyle: .caption1).scaledFont(for: .systemFont(ofSize: 12, weight: .medium))
            return out
        }
        return UIButton(configuration: config).then {
            $0.isUserInteractionEnabled = false
            $0.isAccessibilityElement = false
            $0.setContentHuggingPriority(.required, for: .horizontal)
            $0.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
    }
}
