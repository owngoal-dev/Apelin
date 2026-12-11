import Litext
import LitextAnimation
import MarkdownView
import SwiftUI
import Translation
import UIKit

/// Markdown message view with uniform block spacing, muted inline code, and streaming reveal.
final class ChatMarkdownView: MarkdownStreamView {
    static let blockSpacing: CGFloat = 16
    static let revealDuration: TimeInterval = 0.5
    @objc private dynamic var spokenTextIsCurrent = false

    private static let reveal = LTXFadeInAnimator.Configuration(
        duration: revealDuration, stagger: LTXStaggerSchedule(interval: 0.02, maxTotalDelay: 0.25), curve: .linear, maxBatches: 32,
    )

    convenience init() {
        self.init(viewProvider: ReusableViewProvider())
    }

    override init(viewProvider: ReusableViewProvider) {
        super.init(viewProvider: viewProvider)
        theme.colors.selectionBackground = nil
        theme.spacings.paragraph = Self.blockSpacing
        theme.spacings.list = 0
        theme.colors.codeBackground = Self.halved(theme.colors.codeBackground)
        animator = LTXFadeInAnimator(configuration: Self.reveal)
        contextViewFadeDuration = Self.revealDuration
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(viewProvider:)")
    }

    override func textLabelView(
        _ label: TextLabelView, editMenuForSelection selection: NSRange, suggestedActions: [UIMenuElement],
    ) -> UIMenu? {
        ChatSelectionMenu.menu(for: label, selection: selection, suggestedActions: suggestedActions)
    }

    override func applyDocument(_ document: NSAttributedString, newContextViews: [UIView], animated: Bool) {
        let text = NSMutableAttributedString(attributedString: document)
        while text.length > 0, [10, 13].contains((text.string as NSString).character(at: text.length - 1)) {
            text.deleteCharacters(in: NSRange(location: text.length - 1, length: 1))
        }
        let inlineCodeColor = Self.halved(theme.colors.code)
        text.enumerateAttribute(.font, in: NSRange(location: 0, length: text.length)) { font, range, _ in
            if let font = font as? UIFont, font == theme.fonts.codeInline {
                text.addAttribute(.foregroundColor, value: inlineCodeColor, range: range)
            }
        }
        let nsText = text.string as NSString
        var location = 0
        while location < text.length {
            let range = nsText.paragraphRange(for: NSRange(location: location, length: 1))
            if let style = (text.attribute(.paragraphStyle, at: location, effectiveRange: nil) as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle {
                style.paragraphSpacingBefore = 0
                let usesListSpacing = style.headIndent > 0 && style.paragraphSpacing == theme.spacings.list
                style.paragraphSpacing = NSMaxRange(range) == text.length ? 0 : (usesListSpacing ? theme.spacings.list : Self.blockSpacing)
                // Reserve width for ordered-list ordinals above 50, drawn outside MarkdownView's 16 pt symbol column.
                if let attachment = text.attribute(.litextAttachment, at: location, effectiveRange: nil) as? TextLabel.Attachment {
                    let marker = attachment.attributedStringRepresentation().string.trimmingCharacters(in: .whitespaces)
                    if marker.hasSuffix("."), let number = Int(marker.dropLast()), number > 50 {
                        let font = UIFont.monospacedDigitSystemFont(ofSize: theme.fonts.footnote.pointSize, weight: .regular)
                        let extra = max(0, ceil((marker as NSString).size(withAttributes: [.font: font]).width) + 8 - style.firstLineHeadIndent)
                        style.firstLineHeadIndent += extra
                        style.headIndent += extra
                    }
                }
                text.addAttribute(.paragraphStyle, value: style, range: range)
            }
            location = NSMaxRange(range)
        }
        super.applyDocument(text, newContextViews: newContextViews, animated: animated)
        spokenTextIsCurrent = false
        updateSpokenText()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateSpokenText()
    }

    @objc private dynamic func updateSpokenText() {
        guard window != nil, !spokenTextIsCurrent else { return }
        spokenTextIsCurrent = true
        let spoken = Self.spokenText(textLabelView.attributedText)
        textLabelView.isAccessibilityElement = !spoken.isEmpty
        textLabelView.accessibilityLabel = spoken.isEmpty ? nil : spoken
        textLabelView.accessibilityTraits = .staticText
    }

    @objc dynamic static func spokenText(_ document: NSAttributedString) -> String {
        let text = NSMutableAttributedString(attributedString: document)
        text.enumerateAttribute(.litextAttachment, in: NSRange(location: 0, length: text.length), options: .reverse) { value, range, _ in
            if let attachment = value as? TextLabel.Attachment {
                text.replaceCharacters(in: range, with: attachment.attributedStringRepresentation())
            }
        }
        return text.string.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @objc private dynamic static func halved(_ color: UIColor) -> UIColor {
        UIColor {
            let resolved = color.resolvedColor(with: $0)
            return resolved.withAlphaComponent(resolved.cgColor.alpha * 0.5)
        }
    }
}

/// Fallback selection menu adding Look Up, Translate, and Share when UIKit only provides Copy / Select All.
@MainActor
enum ChatSelectionMenu {
    private final class Delegate: NSObject, TextLabelViewDelegate {
        @objc dynamic func textLabelView(
            _ label: TextLabelView, editMenuForSelection selection: NSRange, suggestedActions: [UIMenuElement],
        ) -> UIMenu? {
            ChatSelectionMenu.menu(for: label, selection: selection, suggestedActions: suggestedActions)
        }
    }

    static let delegate: TextLabelViewDelegate = Delegate()

    static func menu(for label: TextLabelView, selection: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
        let responder = label.subviews.first(where: \.isFirstResponder) ?? label
        guard containsOnlyEditingCommands(suggestedActions, responder: responder) else { return nil }
        let text = label.attributedText.string as NSString
        guard selection.location != NSNotFound, selection.length > 0,
              selection.location <= text.length, selection.length <= text.length - selection.location else { return nil }
        let selected = text.substring(with: selection)
        var actions = [UIAction(title: String(localized: "Look Up"), image: UIImage(systemName: "text.book.closed")) { [weak label] _ in
            guard let label else { return }
            present(UIReferenceLibraryViewController(term: selected), from: label)
        }]
        if #available(iOS 17.4, *) {
            actions.append(UIAction(title: String(localized: "Translate"), image: UIImage(systemName: "character.bubble")) { [weak label] _ in
                guard let label, let window = label.window else { return }
                let page = UIHostingController(rootView: ChatSelectionTranslation(text: selected, anchor: label.convert(anchor(for: selection, in: label), to: window)))
                page.modalPresentationStyle = .overFullScreen
                page.view.backgroundColor = .clear
                present(page, from: label, animated: false)
            })
        }
        actions.append(UIAction(title: String(localized: "Share…"), image: UIImage(systemName: "square.and.arrow.up")) { [weak label] _ in
            guard let label else { return }
            let page = UIActivityViewController(activityItems: [selected], applicationActivities: nil)
            page.popoverPresentationController?.sourceView = label
            page.popoverPresentationController?.sourceRect = anchor(for: selection, in: label)
            present(page, from: label)
        })
        return UIMenu(children: suggestedActions + [UIMenu(options: .displayInline, children: actions)])
    }

    private static func containsOnlyEditingCommands(_ elements: [UIMenuElement], responder: UIResponder) -> Bool {
        elements.allSatisfy { element in
            switch element {
            case let menu as UIMenu: containsOnlyEditingCommands(menu.children, responder: responder)
            case let cmd as UICommand where cmd.attributes.intersection([.disabled, .hidden]).isEmpty && responder.canPerformAction(cmd.action, withSender: nil):
                cmd.action == #selector(UIResponderStandardEditActions.copy(_:)) || cmd.action == #selector(UIResponderStandardEditActions.selectAll(_:))
            case is UICommand: true
            case let action as UIAction where !action.attributes.intersection([.disabled, .hidden]).isEmpty: true
            default: [String(localized: "Copy"), String(localized: "Select All")].contains(element.title)
            }
        }
    }

    private static func anchor(for selection: NSRange, in label: TextLabelView) -> CGRect {
        let selected = label.textLayout.rects(for: selection).map(label.viewRect(fromLayoutRect:)).reduce(CGRect.null) { $0.union($1) }
        let visible = label.window.map { label.convert($0.bounds, from: $0).intersection(label.bounds) } ?? label.bounds
        let rect = selected.intersection(visible)
        return rect.isNull || rect.isEmpty ? visible : rect
    }

    private static func present(_ page: UIViewController, from label: TextLabelView, animated: Bool = true) {
        guard label.window != nil, let controller = label.hostingViewController,
              controller.presentedViewController == nil else { return }
        controller.present(page, animated: animated)
    }
}

@available(iOS 17.4, *)
private struct ChatSelectionTranslation: View {
    let text: String
    let anchor: CGRect
    @State private var isPresented = true
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Color.clear
            .frame(width: max(anchor.width, 1), height: max(anchor.height, 1))
            .translationPresentation(isPresented: $isPresented, text: text)
            .position(x: anchor.midX, y: anchor.midY)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .ignoresSafeArea()
            .onChange(of: isPresented) { _, visible in
                if !visible {
                    dismiss()
                }
            }
    }
}
