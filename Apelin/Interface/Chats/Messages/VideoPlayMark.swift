import UIKit

/// The play symbol centred on a video's thumbnail.
final class VideoPlayMark: UIImageView {
    private static let side: CGFloat = 36

    init() {
        super.init(image: UIImage(
            systemName: "play.circle.fill",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: Self.side).applying(UIImage.SymbolConfiguration(paletteColors: [.white, .black.withAlphaComponent(0.5)])),
        ))
        contentMode = .scaleAspectFit
        isAccessibilityElement = false
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init()")
    }

    @objc dynamic func place(in bounds: CGRect) {
        let side = min(Self.side, bounds.width / 2, bounds.height / 2)
        frame = CGRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side)
    }
}

extension ComposerAttachment {
    /// The picture that stands for this attachment: the image itself, or a video's first frame.
    var pictureData: Data? {
        isImage ? data : video?.frames.first?.data
    }

    var pictureLabel: String {
        video == nil ? name : String(localized: "Video, \(name)")
    }
}
