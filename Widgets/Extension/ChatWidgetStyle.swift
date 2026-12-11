import SwiftUI

struct WidgetTheme {
    let ground, ink, braces, green, amber, red, idle: Color

    static let light = WidgetTheme(ground: .white, ink: Color(hex: 0x111111), braces: Color(hex: 0x1F242E), green: Color(hex: 0x12945A), amber: Color(hex: 0xD08200), red: Color(hex: 0xD03A33), idle: Color.black.opacity(0.24))
    static let dark = WidgetTheme(ground: .black, ink: .white, braces: Color(hex: 0xF4F6FA), green: Color(hex: 0x2BD17E), amber: Color(hex: 0xFFB833), red: Color(hex: 0xFF6161), idle: Color.white.opacity(0.32))
    static let island = dark

    func color(for status: ChatWidgetSnapshot.Chat.Status) -> Color {
        switch status {
        case .working: green
        case .waiting: amber
        case .done: idle
        case .failed: red
        }
    }
}

extension WidgetTheme {
    init(_ colorScheme: ColorScheme) {
        self = colorScheme == .dark ? .dark : .light
    }
}

enum WidgetSpacing {
    static let row: CGFloat = 4, line: CGFloat = 8, card: CGFloat = 16, dotColumn: CGFloat = 16
}

extension Color {
    init(hex: Int) {
        self.init(.sRGB, red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255, opacity: 1)
    }
}

extension Font {
    static func rounded(_ style: Font.TextStyle, _ weight: Font.Weight = .regular) -> Font {
        .system(style, design: .rounded).weight(weight)
    }
}

extension View {
    @ViewBuilder
    func widgetGround(_ color: Color) -> some View {
        if #available(iOS 17.0, *) {
            containerBackground(for: .widget) { color }
        } else {
            padding(WidgetSpacing.card).background(color)
        }
    }
}

struct MarkView: View {
    let size: CGFloat
    let braces: Color

    private static let leaf = Color(hex: 0x2BD17E), crop: CGFloat = 660

    /// Icon braces in 1024-unit space; right brace mirrors the left across x = 512.
    private static let bracesPath: Path = {
        var path = Path()
        path.move(to: .init(x: 326, y: 300))
        path.addCurve(to: .init(x: 262, y: 380), control1: .init(x: 272, y: 300), control2: .init(x: 262, y: 330))
        path.addLine(to: .init(x: 262, y: 456))
        path.addCurve(to: .init(x: 210, y: 512), control1: .init(x: 262, y: 494), control2: .init(x: 248, y: 512))
        path.addCurve(to: .init(x: 262, y: 568), control1: .init(x: 248, y: 512), control2: .init(x: 262, y: 530))
        path.addLine(to: .init(x: 262, y: 644))
        path.addCurve(to: .init(x: 326, y: 724), control1: .init(x: 262, y: 694), control2: .init(x: 272, y: 724))
        let right = path.applying(.init(a: -1, b: 0, c: 0, d: 1, tx: 1024, ty: 0))
        path.addPath(right)
        return path
    }()

    private static let leafPath: Path = {
        var path = Path()
        path.move(to: .init(x: 388, y: 636))
        path.addCurve(to: .init(x: 636, y: 388), control1: .init(x: 388, y: 466), control2: .init(x: 466, y: 388))
        path.addCurve(to: .init(x: 388, y: 636), control1: .init(x: 636, y: 558), control2: .init(x: 558, y: 636))
        path.closeSubpath()
        path.move(to: .init(x: 430, y: 594))
        path.addCurve(to: .init(x: 590, y: 434), control1: .init(x: 478, y: 556), control2: .init(x: 548, y: 490))
        path.addCurve(to: .init(x: 430, y: 594), control1: .init(x: 556, y: 500), control2: .init(x: 486, y: 566))
        path.closeSubpath()
        return path
    }()

    var body: some View {
        let scale = size / Self.crop
        let transform = CGAffineTransform(scaleX: scale, y: scale).translatedBy(x: -(512 - Self.crop / 2), y: -(512 - Self.crop / 2))
        ZStack {
            Self.bracesPath.applying(transform)
                .stroke(braces, style: StrokeStyle(lineWidth: max(1.5, 62 * scale), lineCap: .round, lineJoin: .round))
            Self.leafPath.applying(transform).fill(Self.leaf, style: FillStyle(eoFill: true))
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

struct StatusDot: View {
    let color: Color

    var body: some View {
        Circle().fill(color).frame(width: 8, height: 8).accessibilityHidden(true)
    }
}
