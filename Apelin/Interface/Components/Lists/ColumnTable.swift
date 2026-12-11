import Then
import UIKit

struct TableColumn {
    let title: String
    let samples: [String]
}

final class ColumnTableMetrics {
    static let rowPadding: CGFloat = 16
    static let lineSpacing: CGFloat = 4
    static let columnSpacing: CGFloat = 12

    let isStacked: Bool
    let symbolSize: CGFloat
    let nameFont: UIFont
    let valueFont: UIFont
    let titleFont: UIFont
    let rowHeight: CGFloat
    let trailingSymbolWidth: CGFloat
    let nameLineHeight: CGFloat
    let nameHeight: CGFloat
    let valueLineHeight: CGFloat
    private let minimumNameWidth: CGFloat
    private let widths: [CGFloat]

    init(columns: [TableColumn], category: UIContentSizeCategory, trailingSymbol: Bool = false, nameLines: Int = 1, availableWidth: CGFloat? = nil) {
        let category = category == .unspecified ? UIApplication.shared.preferredContentSizeCategory : category
        let traits = UITraitCollection(preferredContentSizeCategory: category)
        nameFont = .preferredFont(forTextStyle: .body, compatibleWith: traits)
        valueFont = .monospacedDigitSystemFont(ofSize: nameFont.pointSize, weight: .regular)
        titleFont = .systemFont(ofSize: UIFont.preferredFont(forTextStyle: .caption1, compatibleWith: traits).pointSize, weight: .semibold)
        minimumNameWidth = Self.width(of: nameLines > 1 ? "Swift 5.7.2" : "88.8", in: nameFont)
        symbolSize = UIFontMetrics(forTextStyle: .body).scaledValue(for: 20, compatibleWith: traits)
        trailingSymbolWidth = trailingSymbol ? ceil(symbolSize) : 0
        nameLineHeight = ceil(nameFont.lineHeight)
        nameHeight = nameLineHeight * CGFloat(nameLines) + CGFloat(nameLines - 1) * Self.lineSpacing
        valueLineHeight = ceil(valueFont.lineHeight)
        widths = columns.map { [valueFont, titleFont] in
            ($0.samples.map { Self.width(of: $0, in: valueFont) } + [Self.width(of: $0.title, in: titleFont)]).max() ?? 0
        }
        let neededWidth = minimumNameWidth + widths.reduce(0, +) + CGFloat(columns.count) * Self.columnSpacing
            + (trailingSymbol ? trailingSymbolWidth + Self.columnSpacing : 0)
        isStacked = category.isAccessibilityCategory || availableWidth.map { $0 < neededWidth } == true
        rowHeight = isStacked
            ? nameHeight + CGFloat(max(columns.count, 1)) * (Self.lineSpacing + valueLineHeight) + 2 * Self.rowPadding
            : max(nameHeight, valueLineHeight, symbolSize) + 2 * Self.rowPadding
    }

    func layout(in content: CGRect, isRightToLeft: Bool) -> (name: CGRect, columns: [CGRect?], symbol: CGRect?) {
        var trailing = content.maxX
        var symbol: CGRect?
        if trailingSymbolWidth > 0 {
            symbol = CGRect(x: trailing - trailingSymbolWidth, y: content.minY, width: trailingSymbolWidth, height: content.height)
            trailing -= trailingSymbolWidth + Self.columnSpacing
        }
        var shown = widths.count
        while shown > 0, trailing - content.minX - widths.prefix(shown).reduce(0, { $0 + $1 + Self.columnSpacing }) < minimumNameWidth {
            shown -= 1
        }
        var columns = [CGRect?](repeating: nil, count: widths.count)
        for index in (0 ..< shown).reversed() {
            let leading = trailing - widths[index]
            columns[index] = CGRect(x: leading, y: content.minY, width: widths[index], height: content.height)
            trailing = leading - Self.columnSpacing
        }
        let name = CGRect(x: content.minX, y: content.minY, width: max(0, trailing - content.minX), height: content.height)
        return isRightToLeft
            ? (name.mirrored(across: content), columns.map { $0?.mirrored(across: content) }, symbol?.mirrored(across: content))
            : (name, columns, symbol)
    }

    @objc private dynamic static func width(of text: String, in font: UIFont) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }
}

final class ColumnTableHeaderView: UITableViewHeaderFooterView {
    static let reuseIdentifier = "columnHeader"
    private static let bottomSpacing: CGFloat = 7

    private let nameLabel = UILabel().then { $0.textColor = .secondaryLabel }
    @objc private dynamic var titleLabels: [UILabel] = []
    private var metrics: ColumnTableMetrics?

    override init(reuseIdentifier: String?) {
        super.init(reuseIdentifier: reuseIdentifier)
        contentView.addSubview(nameLabel)
        accessibilityElementsHidden = true
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(reuseIdentifier:)")
    }

    func configure(columns: [TableColumn], metrics: ColumnTableMetrics, nameTitle: String? = nil) {
        self.metrics = metrics
        nameLabel.text = nameTitle ?? String(localized: "Name")
        nameLabel.font = metrics.titleFont
        titleLabels.forEach { $0.removeFromSuperview() }
        titleLabels = columns.map { column in
            UILabel().then {
                $0.text = column.title
                $0.font = metrics.titleFont
                $0.textColor = .secondaryLabel
                $0.textAlignment = laysOutRightToLeft ? .left : .right
                contentView.addSubview($0)
            }
        }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let metrics else { return }
        let hidden = metrics.isStacked
        nameLabel.isHidden = hidden
        titleLabels.forEach { $0.isHidden = hidden }
        guard !hidden else { return }
        let margins = contentView.bounds.inset(by: contentView.layoutMargins)
        let line = ceil(metrics.titleFont.lineHeight)
        let layout = metrics.layout(in: CGRect(x: margins.minX, y: contentView.bounds.maxY - line - Self.bottomSpacing, width: margins.width, height: line), isRightToLeft: laysOutRightToLeft)
        nameLabel.frame = layout.name
        for (label, frame) in zip(titleLabels, layout.columns) {
            label.isHidden = frame == nil
            label.frame = frame ?? .zero
        }
    }
}

final class ColumnTableCell: UITableViewCell {
    static let reuseIdentifier = "columnRow"

    private let nameLabel = UILabel().then { $0.lineBreakMode = .byTruncatingMiddle }
    private let subtitleLabel = UILabel().then { $0.textColor = .secondaryLabel }
    private let symbolView = UIImageView().then { $0.contentMode = .center }
    @objc private dynamic var valueLabels: [UILabel] = []
    private var metrics: ColumnTableMetrics?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        [nameLabel, subtitleLabel, symbolView].forEach(contentView.addSubview)
        isAccessibilityElement = true
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(style:reuseIdentifier:)")
    }

    func configure(
        name: NSAttributedString, accessibilityName: String, subtitle: String? = nil,
        values: [String], columns: [TableColumn], metrics: ColumnTableMetrics,
        symbol: UIImage? = nil, symbolTint: UIColor = .tintColor,
    ) {
        self.metrics = metrics
        symbolView.image = symbol
        symbolView.tintColor = symbolTint
        symbolView.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: metrics.symbolSize, weight: .light)
        if valueLabels.count != values.count {
            valueLabels.forEach { $0.removeFromSuperview() }
            valueLabels = values.map { _ in
                UILabel().then {
                    $0.textColor = .secondaryLabel
                    $0.adjustsFontSizeToFitWidth = true
                    $0.minimumScaleFactor = 0.7
                    contentView.addSubview($0)
                }
            }
        }
        nameLabel.font = metrics.nameFont
        nameLabel.attributedText = name
        subtitleLabel.text = subtitle
        subtitleLabel.font = metrics.nameFont
        subtitleLabel.isHidden = subtitle == nil
        let titles = columns.map(\.title)
        for (label, (title, value)) in zip(valueLabels, zip(titles, values)) {
            label.font = metrics.valueFont
            label.text = metrics.isStacked ? "\(title) \(value)" : value
        }
        accessibilityLabel = accessibilityName
        accessibilityValue = zip(titles, values).map { "\($0) \($1)" }.joined(separator: ", ")
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let metrics else { return }
        let content = contentView.bounds.inset(by: contentView.layoutMargins)
        let rtl = laysOutRightToLeft
        let columns: [CGRect?]
        if metrics.isStacked {
            symbolView.isHidden = symbolView.image == nil
            symbolView.frame = directionalFrame(CGRect(x: content.maxX - metrics.trailingSymbolWidth, y: content.minY, width: metrics.trailingSymbolWidth, height: metrics.symbolSize), across: content)
            nameLabel.frame = directionalFrame(CGRect(x: content.minX, y: contentView.bounds.minY + ColumnTableMetrics.rowPadding, width: content.width - metrics.trailingSymbolWidth - ColumnTableMetrics.columnSpacing, height: metrics.nameLineHeight), across: content)
            columns = valueLabels.indices.map { index in
                let y = nameLabel.frame.minY + metrics.nameHeight + CGFloat(index) * (ColumnTableMetrics.lineSpacing + metrics.valueLineHeight) + ColumnTableMetrics.lineSpacing
                return CGRect(x: nameLabel.frame.minX, y: y, width: nameLabel.frame.width, height: metrics.valueLineHeight)
            }
        } else {
            let layout = metrics.layout(in: content, isRightToLeft: rtl)
            symbolView.isHidden = layout.symbol == nil || symbolView.image == nil
            symbolView.frame = layout.symbol.map { CGRect(x: $0.minX, y: contentView.bounds.minY, width: $0.width, height: contentView.bounds.height) } ?? .zero
            nameLabel.frame = CGRect(x: layout.name.minX, y: pixelAligned(contentView.bounds.midY - metrics.nameHeight / 2), width: layout.name.width, height: metrics.nameLineHeight)
            let valueY = pixelAligned(nameLabel.frame.minY + metrics.nameFont.ascender - metrics.valueFont.ascender)
            columns = layout.columns.map { $0.map { CGRect(x: $0.minX, y: valueY, width: $0.width, height: metrics.valueLineHeight) } }
        }
        let alignment: NSTextAlignment = metrics.isStacked ? .natural : (rtl ? .left : .right)
        for (label, frame) in zip(valueLabels, columns) {
            label.isHidden = frame == nil
            label.frame = frame ?? .zero
            label.textAlignment = alignment
        }
        subtitleLabel.frame = CGRect(x: nameLabel.frame.minX, y: nameLabel.frame.maxY + ColumnTableMetrics.lineSpacing, width: nameLabel.frame.width, height: metrics.nameLineHeight)
    }

    @objc private dynamic func pixelAligned(_ value: CGFloat) -> CGFloat {
        let scale = max(traitCollection.displayScale, 1)
        return (value * scale).rounded() / scale
    }
}
