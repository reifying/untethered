// SelectableText.swift
// A cross-platform text view with reliable native text selection.
// Replaces Text + .textSelection(.enabled) which is unreliable inside ScrollView.

import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

struct SelectableText: View {
    let text: String
    var isMonospaced: Bool = false
    var fontSize: CGFloat? = nil
    var textColor: Color? = nil
    /// Make web links in `text` tappable (see `LinkDetector`). Off by default:
    /// detection is wasted work on large non-message text such as debug logs.
    var detectsLinks: Bool = false
    /// Show `text` as rendered Markdown (headings, lists, code, tables). Links in it are
    /// clickable whatever `detectsLinks` says.
    var rendersMarkdown: Bool = false

    var body: some View {
        #if os(iOS)
        SelectableTextView_iOS(
            text: text,
            isMonospaced: isMonospaced,
            fontSize: fontSize,
            textColor: textColor,
            detectsLinks: detectsLinks,
            rendersMarkdown: rendersMarkdown
        )
        #elseif os(macOS)
        SelectableTextView_macOS(
            text: text,
            isMonospaced: isMonospaced,
            fontSize: fontSize,
            textColor: textColor,
            detectsLinks: detectsLinks,
            rendersMarkdown: rendersMarkdown
        )
        #endif
    }
}

/// Remembers the attributed content last written into the platform text view.
/// Rewriting identical content resets the user's selection, and SwiftUI calls
/// update for unrelated state changes (e.g. the Read Aloud button flipping).
final class SelectableTextCoordinator {
    var appliedContent: NSAttributedString?
    /// The source and mode `appliedContent` was built from, so an update with the same
    /// text does not render the Markdown again.
    var appliedKey: SelectableTextContent.Key?
}

/// What a selectable text view shows for a given text and mode. Kept out of the views
/// so it can be tested.
enum SelectableTextContent {
    struct Key: Equatable {
        let text: String
        let rendersMarkdown: Bool
        let detectsLinks: Bool
        let fontSize: CGFloat
        let isMonospaced: Bool
        let color: MarkdownColor
    }

    /// The attributed content for `key`, or nil when the view should show plain text
    /// (no links, no Markdown).
    static func make(_ key: Key, font: MarkdownFont, color: MarkdownColor) -> NSAttributedString? {
        if key.rendersMarkdown {
            return MarkdownRenderer.render(key.text, style: .standard(baseSize: font.pointSize, textColor: color))
        }
        if key.detectsLinks {
            return LinkDetector.attributedText(key.text, attributes: [.font: font, .foregroundColor: color])
        }
        return nil
    }
}

#if os(iOS)
/// UITextView subclass that reports its full word-wrapped height as intrinsic
/// content size, so SwiftUI ScrollView gives it the room it needs.
///
/// The default UITextView returns an intrinsicContentSize that's computed without
/// knowing the eventual width, so SwiftUI clips the view after only a few lines.
/// Recomputing in layoutSubviews (when bounds.width is known) and forcing a
/// re-invalidation reports the correct full height.
private final class WrappingTextView: UITextView {
    override var intrinsicContentSize: CGSize {
        let width = bounds.width > 0 ? bounds.width : UIScreen.main.bounds.width
        let size = sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: width, height: ceil(size.height))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // Re-publish intrinsic size now that bounds.width is known.
        invalidateIntrinsicContentSize()
    }
}

struct SelectableTextView_iOS: UIViewRepresentable {
    let text: String
    let isMonospaced: Bool
    let fontSize: CGFloat?
    let textColor: Color?
    let detectsLinks: Bool
    let rendersMarkdown: Bool

    func makeCoordinator() -> SelectableTextCoordinator { SelectableTextCoordinator() }

    func makeUIView(context: Context) -> UITextView {
        let textView = WrappingTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.isScrollEnabled = false
        textView.backgroundColor = .clear
        textView.textContainerInset = .zero
        textView.textContainer.lineFragmentPadding = 0
        textView.textContainer.widthTracksTextView = true
        textView.textContainer.lineBreakMode = .byWordWrapping
        // Allow horizontal narrowing so the view conforms to the SwiftUI ScrollView width.
        // Resist vertical compression and don't hug vertically so the view grows to its
        // full intrinsic height.
        textView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textView.setContentCompressionResistancePriority(.required, for: .vertical)
        textView.setContentHuggingPriority(.defaultLow, for: .vertical)
        return textView
    }

    func updateUIView(_ textView: UITextView, context: Context) {
        let key = SelectableTextContent.Key(text: text, rendersMarkdown: rendersMarkdown, detectsLinks: detectsLinks,
                                            fontSize: uiFont.pointSize, isMonospaced: isMonospaced, color: uiColor)
        if context.coordinator.appliedKey == key, context.coordinator.appliedContent != nil {
            // Same text and mode: keep the user's selection.
        } else if let content = SelectableTextContent.make(key, font: uiFont, color: uiColor) {
            // A non-editable, selectable UITextView opens `.link` runs on tap.
            if context.coordinator.appliedContent != content {
                textView.attributedText = content
                context.coordinator.appliedContent = content
            }
            context.coordinator.appliedKey = key
        } else {
            // Coming back from attributed content: drop its paragraph styles and links too.
            let hadAttributedContent = context.coordinator.appliedContent != nil
            context.coordinator.appliedContent = nil
            context.coordinator.appliedKey = nil
            if hadAttributedContent || textView.text != text {
                textView.attributedText = NSAttributedString(string: text)
            }
            textView.font = uiFont
            textView.textColor = uiColor
        }
        textView.invalidateIntrinsicContentSize()
    }

    private var uiFont: UIFont {
        let size = fontSize ?? UIFont.preferredFont(forTextStyle: .body).pointSize
        if isMonospaced {
            return UIFont.monospacedSystemFont(ofSize: size, weight: .regular)
        } else {
            return UIFont.systemFont(ofSize: size)
        }
    }

    private var uiColor: UIColor {
        if let color = textColor {
            return UIColor(color)
        }
        return .label
    }
}
#endif

#if os(macOS)
/// NSTextView subclass that reports its full word-wrapped height as intrinsic content size,
/// so SwiftUI ScrollView gives it the room it needs. Mirrors the iOS WrappingTextView fix.
private final class WrappingNSTextView: NSTextView {
    override var intrinsicContentSize: NSSize {
        guard let layoutManager = layoutManager, let textContainer = textContainer else {
            return super.intrinsicContentSize
        }
        let width = bounds.width > 0 ? bounds.width : 500
        textContainer.size = NSSize(width: width, height: .greatestFiniteMagnitude)
        layoutManager.ensureLayout(for: textContainer)
        let usedHeight = layoutManager.usedRect(for: textContainer).height
        return NSSize(width: NSView.noIntrinsicMetric, height: ceil(usedHeight))
    }

    override func layout() {
        super.layout()
        invalidateIntrinsicContentSize()
    }
}

struct SelectableTextView_macOS: NSViewRepresentable {
    let text: String
    let isMonospaced: Bool
    let fontSize: CGFloat?
    let textColor: Color?
    let detectsLinks: Bool
    let rendersMarkdown: Bool

    func makeCoordinator() -> SelectableTextCoordinator { SelectableTextCoordinator() }

    func makeNSView(context: Context) -> NSTextView {
        // Bare NSTextView (no NSScrollView wrapper) — the enclosing SwiftUI ScrollView
        // handles scrolling. Wrapping in NSScrollView causes nested-scrolling issues
        // and a fixed intrinsicContentSize that doesn't grow with the message.
        let textView = WrappingNSTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.backgroundColor = .clear
        textView.drawsBackground = false
        textView.textContainerInset = .zero
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        return textView
    }

    func updateNSView(_ textView: NSTextView, context: Context) {
        let key = SelectableTextContent.Key(text: text, rendersMarkdown: rendersMarkdown, detectsLinks: detectsLinks,
                                            fontSize: nsFont.pointSize, isMonospaced: isMonospaced, color: nsColor)
        if context.coordinator.appliedKey == key, context.coordinator.appliedContent != nil {
            // Same text and mode: keep the user's selection.
        } else if let content = SelectableTextContent.make(key, font: nsFont, color: nsColor) {
            // A non-editable, selectable NSTextView opens `.link` runs on click.
            if context.coordinator.appliedContent != content {
                textView.textStorage?.setAttributedString(content)
                context.coordinator.appliedContent = content
            }
            context.coordinator.appliedKey = key
        } else {
            // Coming back from attributed content: drop its paragraph styles and links too.
            let hadAttributedContent = context.coordinator.appliedContent != nil
            context.coordinator.appliedContent = nil
            context.coordinator.appliedKey = nil
            if hadAttributedContent || textView.string != text {
                textView.textStorage?.setAttributedString(NSAttributedString(string: text))
            }
            textView.font = nsFont
            textView.textColor = nsColor
        }
        textView.invalidateIntrinsicContentSize()
    }

    private var nsFont: NSFont {
        let size = fontSize ?? NSFont.systemFontSize
        if isMonospaced {
            return NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
        } else {
            return NSFont.systemFont(ofSize: size)
        }
    }

    private var nsColor: NSColor {
        if let color = textColor {
            return NSColor(color)
        }
        return .labelColor
    }
}
#endif
