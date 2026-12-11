import AlertController
import ApelinProtocol
import CoreImage.CIFilterBuiltins
import Photos
import PhotosUI
import SnapKit
import SPIndicator
import UIKit

final class RepositoryCardController: UIViewController, PHPickerViewControllerDelegate {
    private let repository: DistributionRepository
    private var style: RepositoryCardStyle
    private let cardView = RepositoryCardView()

    @objc private dynamic lazy var saveItem = UIBarButtonItem.text(String(localized: "Save")) { [weak self] in self?.saveToPhotos() }
    @objc private dynamic lazy var moreItem = UIBarButtonItem.deferredMoreMenu { [weak self] in self?.menuActions() ?? [] }

    init(repository: DistributionRepository) {
        self.repository = repository
        style = RepositoryCardStyle.load(for: repository)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable) required init?(coder _: NSCoder) {
        fatalError("Use init(repository:)")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Repository Card")
        view.backgroundColor = .systemGroupedBackground
        navigationItem.rightBarButtonItems = [saveItem, moreItem]
        view.addSubview(cardView)
        let canvas = RepositoryCardView.canvas
        cardView.snp.makeConstraints { make in
            make.centerX.equalTo(view.safeAreaLayoutGuide)
            make.centerY.equalTo(view.safeAreaLayoutGuide).priority(.high)
            make.top.greaterThanOrEqualTo(view.safeAreaLayoutGuide).offset(24)
            make.bottom.lessThanOrEqualTo(view.safeAreaLayoutGuide).offset(-24)
            make.width.equalTo(cardView.snp.height).multipliedBy(canvas.width / canvas.height)
            make.width.lessThanOrEqualTo(canvas.width)
            make.width.lessThanOrEqualTo(view.safeAreaLayoutGuide).offset(-48)
            make.width.equalTo(canvas.width).priority(.high)
        }
        updateCard()
    }

    @objc private dynamic func menuActions() -> [UIMenuElement] {
        let open = UIAction(title: String(localized: "Open in Irisin…"), image: UIImage(systemName: "arrow.up.forward.app")) { [weak self] _ in
            if let source = self?.repository.sourceURL, let url = URL(string: RepositoryCard.irisinLink(source: source)) {
                UIApplication.shared.open(url)
            }
        }
        let actions: [UIMenuElement] = [
            UIAction(title: String(localized: "Choose Icon…"), image: UIImage(systemName: "photo")) { [weak self] _ in self?.chooseIcon() },
            style.icon.map { _ in
                UIAction(title: String(localized: "Remove Icon"), image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in self?.change { $0.icon = nil } }
            },
            UIAction(title: String(localized: "Edit Title…"), image: UIImage(systemName: "character.cursor.ibeam")) { [weak self] _ in self?.editTitle() },
        ].compactMap(\.self)
        return [UIMenu(options: .displayInline, children: [open]), UIMenu(options: .displayInline, children: actions)]
    }

    @objc private dynamic func updateCard() {
        cardView.card = RepositoryCard(repository: repository, style: style)
    }

    private func change(_ edit: (inout RepositoryCardStyle) -> Void) {
        edit(&style)
        style.save(for: repository)
        updateCard()
    }

    @objc private dynamic func editTitle() {
        present(AlertInputViewController(
            title: "Edit Title", message: "Leave it empty to use the repository’s name.",
            placeholder: "Title", text: style.title ?? "", doneButtonText: "Save",
            onConfirm: { [weak self] text in
                let title = text.trimmingCharacters(in: .whitespacesAndNewlines)
                self?.change { $0.title = title.isEmpty ? nil : title }
            },
        ), animated: true)
    }

    @objc private dynamic func chooseIcon() {
        var config = PHPickerConfiguration()
        config.filter = .images
        config.selectionLimit = 1
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = self
        present(picker, animated: true)
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        guard let provider = results.first?.itemProvider, provider.canLoadObject(ofClass: UIImage.self) else { return }
        provider.loadObject(ofClass: UIImage.self) { [weak self] object, _ in
            let data = (object as? UIImage).flatMap(RepositoryCardStyle.iconData(from:))
            DispatchQueue.main.async {
                guard let self else { return }
                if let data {
                    self.change { $0.icon = data }
                } else {
                    self.presentNotice(title: "Unable to Choose Icon", message: "The image could not be read.")
                }
            }
        }
    }

    @objc private dynamic func saveToPhotos() {
        guard let card = cardView.card, let data = RepositoryCardView.image(of: card).pngData() else { return }
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { [weak self] status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async { self?.presentNotice(title: "Unable to Save Image", message: "Allow Apelin to add photos in Settings.") }
                return
            }
            PHPhotoLibrary.shared().performChanges({ PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: nil) }) { [weak self] saved, error in
                DispatchQueue.main.async {
                    if saved {
                        SPIndicator.present(title: String(localized: "Saved"), preset: .done, haptic: .success)
                    } else {
                        self?.presentNotice(title: "Unable to Save Image", message: error?.readableMessage ?? "")
                    }
                }
            }
        }
    }
}

struct RepositoryCard {
    var title, address, owner: String
    var icon: UIImage
    let modules: [[Bool]]

    init(repository: DistributionRepository, style: RepositoryCardStyle) {
        let parts = repository.fullName.split(separator: "/", maxSplits: 1).map(String.init)
        owner = parts.first ?? repository.fullName
        title = style.title ?? parts.last ?? repository.fullName
        address = repository.sourceURL
            .replacingOccurrences(of: #"^https?://"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"/+$"#, with: "", options: .regularExpression)
        icon = style.icon.flatMap(UIImage.init(data:)) ?? UIImage(named: "AppIconMark") ?? UIImage()
        modules = Self.modules(for: Self.irisinLink(source: repository.sourceURL))
    }

    static func irisinLink(source: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+#%")
        return "irisin://repository/add?url=" + (source.addingPercentEncoding(withAllowedCharacters: allowed) ?? source)
    }

    private static func modules(for text: String) -> [[Bool]] {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage, let image = CIContext().createCGImage(output, from: output.extent) else { return [] }
        let (width, height) = (image.width, image.height)
        var pixels = [UInt8](repeating: 255, count: width * height)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let ctx = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn, width > 2, height > 2 else { return [] }
        return (1 ..< height - 1).map { y in (1 ..< width - 1).map { x in pixels[y * width + x] < 128 } }
    }
}

struct RepositoryCardStyle: Codable, Equatable {
    var title: String?
    var icon: Data?
    static let iconSide: CGFloat = 256

    private static func key(_ repository: DistributionRepository) -> String {
        "repositoryCard." + repository.fullName
    }

    static func load(for repository: DistributionRepository) -> RepositoryCardStyle {
        UserDefaults.standard.data(forKey: key(repository))
            // persisted-read: one preference, a card's look; its default is harmless
            .flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? RepositoryCardStyle()
    }

    func save(for repository: DistributionRepository) {
        UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: Self.key(repository))
    }

    static func iconData(from image: UIImage) -> Data? {
        let side = min(image.size.width, image.size.height)
        guard side > 0 else { return nil }
        let scale = min(1, iconSide / side)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let target = CGSize(width: side * scale, height: side * scale)
        return UIGraphicsImageRenderer(size: target, format: format).pngData { _ in
            let drawn = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            image.draw(in: CGRect(x: (target.width - drawn.width) / 2, y: (target.height - drawn.height) / 2, width: drawn.width, height: drawn.height))
        }
    }
}

final class RepositoryCardView: UIView {
    static let canvas = CGSize(width: 400, height: 570)
    private static let ink = UIColor(red: 0.12, green: 0.14, blue: 0.17, alpha: 1)
    private static let page = UIColor(red: 0xF2 / 255, green: 0xF2 / 255, blue: 0xF7 / 255, alpha: 1)

    var card: RepositoryCard? {
        didSet { setNeedsDisplay(); updateAccessibility() }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        contentMode = .redraw
        isAccessibilityElement = true
        accessibilityTraits = .image
    }

    @available(*, unavailable) required init?(coder _: NSCoder) {
        fatalError("Use init(frame:)")
    }

    override func draw(_: CGRect) {
        guard let card, let context = UIGraphicsGetCurrentContext() else { return }
        context.scaleBy(x: bounds.width / Self.canvas.width, y: bounds.height / Self.canvas.height)
        Self.draw(card)
    }

    @objc private dynamic func updateAccessibility() {
        guard let card else { return }
        accessibilityLabel = [String(localized: "Repository Card"), card.title, card.address, String(localized: "Scan with Camera to add in Irisin"), "@" + card.owner].joined(separator: ", ")
    }

    static func image(of card: RepositoryCard) -> UIImage {
        let margin: CGFloat = 40
        let size = CGSize(width: canvas.width + margin * 2, height: canvas.height + margin * 2)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            page.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            let cg = context.cgContext
            cg.translateBy(x: margin, y: margin)
            cg.saveGState()
            cg.setShadow(offset: CGSize(width: 0, height: 4), blur: 24, color: UIColor.black.withAlphaComponent(0.08).cgColor)
            UIColor.white.setFill()
            shape.fill()
            cg.restoreGState()
            draw(card)
        }
    }

    @objc private dynamic static func font(_ weight: UIFont.Weight) -> UIFont {
        let system = UIFont.systemFont(ofSize: 17, weight: weight)
        return system.fontDescriptor.withDesign(.rounded).map { UIFont(descriptor: $0, size: 17) } ?? system
    }

    @objc private dynamic static var shape: UIBezierPath {
        let bounds = CGRect(origin: .zero, size: canvas)
        let path = UIBezierPath(roundedRect: bounds, cornerRadius: 24)
        path.append(UIBezierPath(roundedRect: CGRect(x: bounds.midX - 30, y: 20, width: 60, height: 11), cornerRadius: 5.5))
        path.usesEvenOddFillRule = true
        return path
    }

    private static func draw(_ card: RepositoryCard) {
        let bounds = CGRect(origin: .zero, size: canvas)
        UIColor.white.setFill()
        shape.fill()
        let iconRect = CGRect(x: bounds.midX - 32, y: 65, width: 64, height: 64)
        UIGraphicsGetCurrentContext()?.saveGState()
        UIBezierPath(roundedRect: iconRect, cornerRadius: 15).addClip()
        card.icon.draw(in: iconRect)
        UIGraphicsGetCurrentContext()?.restoreGState()
        let muted = ink.withAlphaComponent(0.5)
        line(card.title, font(.bold), ink, y: 145)
        line(card.address, font(.regular), muted, y: 170)
        let qrBottom = drawModules(card.modules, top: 210, side: 248)
        line(String(localized: "Scan with Camera to add in Irisin"), font(.regular), muted, y: qrBottom + 30)
        line("@" + card.owner, font(.regular), muted, y: qrBottom + 54)
    }

    @objc private dynamic static func line(_ text: String, _ font: UIFont, _ color: UIColor, y: CGFloat) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byTruncatingTail
        (text as NSString).draw(
            with: CGRect(x: 32, y: y, width: canvas.width - 64, height: font.lineHeight),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
            attributes: [.font: font, .foregroundColor: color, .paragraphStyle: paragraph], context: nil,
        )
    }

    @objc private dynamic static func drawModules(_ modules: [[Bool]], top: CGFloat, side: CGFloat) -> CGFloat {
        let count = modules.count
        guard count > 0 else { return top }
        let cell = side / CGFloat(count)
        let origin = CGPoint(x: (canvas.width - side) / 2, y: top)
        let finders = [(0, 0), (count - 7, 0), (0, count - 7)]
        let path = UIBezierPath()
        for (y, row) in modules.enumerated() {
            for (x, dark) in row.enumerated() where dark && !finders.contains(where: { x >= $0.0 && x < $0.0 + 7 && y >= $0.1 && y < $0.1 + 7 }) {
                path.append(UIBezierPath(rect: CGRect(x: origin.x + CGFloat(x) * cell, y: origin.y + CGFloat(y) * cell, width: cell, height: cell)))
            }
        }
        for (fx, fy) in finders {
            let outer = CGRect(x: origin.x + CGFloat(fx) * cell, y: origin.y + CGFloat(fy) * cell, width: cell * 7, height: cell * 7)
            let ring = UIBezierPath(roundedRect: outer, cornerRadius: cell * 2)
            ring.append(UIBezierPath(roundedRect: outer.insetBy(dx: cell, dy: cell), cornerRadius: cell * 1.2).reversing())
            path.append(ring)
            path.append(UIBezierPath(roundedRect: outer.insetBy(dx: cell * 2, dy: cell * 2), cornerRadius: cell * 0.9))
        }
        ink.setFill()
        path.fill()
        return top + side
    }
}
