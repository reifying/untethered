// MarkdownRenderer.swift
// Turns a message's Markdown into an attributed string for a selectable text view.
//
// Foundation parses the Markdown (`AttributedString(markdown:)` with full syntax) but
// only records the structure — headings, lists, code blocks, tables — as presentation
// intents; it draws none of it. This file walks those intents and gives each block
// its fonts, indents and spacing. The result stays in a plain NSTextView/UITextView,
// so text selection, copying and link clicks keep working as they did for plain text.
//
// Single newlines inside a paragraph stay line breaks (as in chat apps and GitHub
// comments), because agent replies use them for layout more often than not.

import Foundation
#if os(iOS)
import UIKit
typealias MarkdownFont = UIFont
typealias MarkdownColor = UIColor
#elseif os(macOS)
import AppKit
typealias MarkdownFont = NSFont
typealias MarkdownColor = NSColor
#endif

enum MarkdownRenderer {
    struct Style {
        var baseSize: CGFloat
        var textColor: MarkdownColor
        var secondaryColor: MarkdownColor
        var codeBackground: MarkdownColor
        var borderColor: MarkdownColor

        static func standard(baseSize: CGFloat, textColor: MarkdownColor) -> Style {
            #if os(iOS)
            return Style(baseSize: baseSize, textColor: textColor,
                         secondaryColor: .secondaryLabel,
                         codeBackground: .tertiarySystemFill,
                         borderColor: .separator)
            #else
            return Style(baseSize: baseSize, textColor: textColor,
                         secondaryColor: .secondaryLabelColor,
                         codeBackground: .quaternaryLabelColor,
                         borderColor: .separatorColor)
            #endif
        }
    }

    /// Bullet glyphs by list depth (1-based); deeper lists reuse the last.
    static let bullets = ["•", "◦", "▪"]

    static func render(_ markdown: String, style: Style) -> NSAttributedString {
        let parsed: AttributedString
        do {
            parsed = try AttributedString(
                markdown: markdown,
                options: .init(interpretedSyntax: .full,
                               failurePolicy: .returnPartiallyParsedIfPossible)
            )
        } catch {
            LogManager.shared.log("MarkdownRenderer: could not parse \(markdown.utf16.count) chars of Markdown, showing it as plain text: \(error)", category: "MarkdownRenderer")
            return LinkDetector.attributedText(markdown, attributes: [
                .font: MarkdownFont.systemFont(ofSize: style.baseSize),
                .foregroundColor: style.textColor,
            ])
        }
        var builder = Builder(style: style)
        for run in parsed.runs {
            builder.append(String(parsed[run.range].characters),
                           block: run.presentationIntent,
                           inline: run.inlinePresentationIntent ?? [],
                           link: run.link ?? run.imageURL)
        }
        return builder.finish()
    }

    // MARK: - Builder

    private struct Builder {
        let style: Style
        let output = NSMutableAttributedString()
        /// The block being filled, and its intent. Flushed when the next block starts.
        var blockText = NSMutableAttributedString()
        var blockIntent: PresentationIntent?
        /// List items that already have their bullet (an item can hold several paragraphs).
        var markedListItems = Set<Int>()
        #if os(macOS)
        var tables: [Int: NSTextTable] = [:]
        /// Boxes for code blocks and quotes, by intent identity, so a block's paragraphs share one.
        var codeBlocks: [Int: NSTextBlock] = [:]
        #endif

        init(style: Style) { self.style = style }

        mutating func append(_ text: String, block: PresentationIntent?,
                             inline: InlinePresentationIntent, link: URL?) {
            if blockIntent?.components.first?.identity != block?.components.first?.identity {
                flush(next: block)
                blockIntent = block
                startBlock()
            }
            var piece = text
            if inline.contains(.softBreak) || inline.contains(.lineBreak) { piece = "\n" }
            if Self.kind(of: block, matching: { if case .codeBlock = $0 { return true }; return false }) != nil,
               piece.hasSuffix("\n") {
                // A fenced block's text ends with its closing newline; the block separator adds one.
                piece.removeLast()
            }
            var attributes: [NSAttributedString.Key: Any] = [
                .font: font(block: block, inline: inline),
                .foregroundColor: color(block: block),
            ]
            if inline.contains(.code) { attributes[.backgroundColor] = style.codeBackground }
            if inline.contains(.strikethrough) {
                attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
            if let link { attributes[.link] = link }
            blockText.append(NSAttributedString(string: piece, attributes: attributes))
        }

        /// Bullet or number in front of the first paragraph of each list item.
        private mutating func startBlock() {
            guard let block = blockIntent,
                  let item = block.components.first(where: {
                      if case .listItem = $0.kind { return true }; return false
                  }),
                  !markedListItems.contains(item.identity),
                  case .listItem(let ordinal) = item.kind else { return }
            markedListItems.insert(item.identity)
            // The innermost list decides between a number and a bullet.
            let innermostList = block.components.first(where: {
                switch $0.kind {
                case .orderedList, .unorderedList: return true
                default: return false
                }
            })
            var ordered = false
            if case .orderedList = innermostList?.kind { ordered = true }
            let depth = Self.listDepth(block)
            let marker = ordered ? "\(ordinal)." : MarkdownRenderer.bullets[min(depth, MarkdownRenderer.bullets.count) - 1]
            blockText.append(NSAttributedString(string: marker + "\t", attributes: [
                .font: MarkdownFont.systemFont(ofSize: style.baseSize),
                .foregroundColor: ordered ? style.textColor : style.secondaryColor,
            ]))
        }

        /// End the current block and append it, followed by what separates it from `next`.
        private mutating func flush(next: PresentationIntent?) {
            guard let block = blockIntent else { return }
            let text = blockText
            blockText = NSMutableAttributedString()
            if output.length > 0 {
                // The separator ends the previous paragraph, so it carries that paragraph's style.
                let previous = output.attributes(at: output.length - 1, effectiveRange: nil)
                output.append(NSAttributedString(string: "\n", attributes: previous))
            }
            let start = output.length
            output.append(text)
            applyParagraphStyles(to: NSRange(location: start, length: text.length), block: block, next: next)
        }

        mutating func finish() -> NSAttributedString {
            flush(next: nil)
            blockIntent = nil
            addDetectedLinks()
            return output
        }

        // MARK: Paragraph styles

        /// A block can span several paragraphs (a code block's lines, a paragraph with line
        /// breaks). The first gets the block's first-line indent (where a bullet sits); the
        /// rest line up with the text; only the last gets the space below the block.
        private mutating func applyParagraphStyles(to range: NSRange, block: PresentationIntent,
                                                   next: PresentationIntent?) {
            let string = output.string as NSString
            var paragraphs: [NSRange] = []
            string.enumerateSubstrings(in: range, options: [.byParagraphs, .substringNotRequired]) { _, _, enclosing, _ in
                paragraphs.append(enclosing)
            }
            if paragraphs.isEmpty { paragraphs = [range] }
            let spacing = spacingAfter(block, next: next)
            let textBlock = self.textBlock(for: block)
            for (index, paragraph) in paragraphs.enumerated() {
                let paragraphStyle = baseParagraphStyle(for: block)
                if index > 0 { paragraphStyle.firstLineHeadIndent = paragraphStyle.headIndent }
                paragraphStyle.paragraphSpacing = index == paragraphs.count - 1 ? spacing : 0
                if index == 0, case .header = block.components.first?.kind, output.length > range.length {
                    paragraphStyle.paragraphSpacingBefore = style.baseSize * 0.5
                }
                #if os(macOS)
                if let textBlock { paragraphStyle.textBlocks = [textBlock] }
                #else
                _ = textBlock
                #endif
                output.addAttribute(.paragraphStyle, value: paragraphStyle, range: paragraph)
            }
        }

        private func baseParagraphStyle(for block: PresentationIntent) -> NSMutableParagraphStyle {
            let paragraphStyle = NSMutableParagraphStyle()
            let step = style.baseSize * 1.6
            let listDepth = Self.listDepth(block)
            let quoteDepth = block.components.filter {
                if case .blockQuote = $0.kind { return true }; return false
            }.count
            #if os(macOS)
            // The Mac draws a quote in a box with a bar and padding (see textBlock(for:)).
            var indent = CGFloat(max(quoteDepth - 1, 0)) * step
            #else
            var indent = CGFloat(quoteDepth) * step
            #endif
            if listDepth > 0 {
                let markerColumn = indent + CGFloat(listDepth - 1) * step
                indent = markerColumn + step
                paragraphStyle.firstLineHeadIndent = markerColumn
                paragraphStyle.headIndent = indent
                paragraphStyle.tabStops = [NSTextTab(textAlignment: .left, location: indent)]
                paragraphStyle.defaultTabInterval = step
            } else {
                paragraphStyle.firstLineHeadIndent = indent
                paragraphStyle.headIndent = indent
            }
            switch block.components.first?.kind {
            case .codeBlock:
                #if os(iOS)
                // The Mac draws code blocks in a shaded box (see textBlock(for:)); iOS indents them.
                paragraphStyle.firstLineHeadIndent += style.baseSize
                paragraphStyle.headIndent += style.baseSize
                #endif
            case .thematicBreak:
                paragraphStyle.alignment = .center
            default:
                break
            }
            paragraphStyle.lineSpacing = style.baseSize * 0.15
            return paragraphStyle
        }

        private func spacingAfter(_ block: PresentationIntent, next: PresentationIntent?) -> CGFloat {
            guard let next else { return 0 }
            // Items of one list sit close together; everything else gets a paragraph gap.
            let blockItem = Self.innermostListItem(block)
            let nextItem = Self.innermostListItem(next)
            if blockItem != nil, nextItem != nil, Self.listDepth(next) >= 1,
               Self.sharesList(block, next) {
                return style.baseSize * 0.25
            }
            if Self.cellComponent(block) != nil, Self.cellComponent(next) != nil,
               Self.tableIdentity(block) == Self.tableIdentity(next) {
                return 0
            }
            return style.baseSize * 0.7
        }

        // MARK: Tables

        static func cellComponent(_ block: PresentationIntent?) -> PresentationIntent.IntentType? {
            block?.components.first(where: { if case .tableCell = $0.kind { return true }; return false })
        }

        #if os(macOS)
        /// The box a paragraph is drawn in: a table cell, or the shaded box of a code block.
        private mutating func textBlock(for block: PresentationIntent) -> NSTextBlock? {
            if case .codeBlock = block.components.first?.kind, let identity = block.components.first?.identity {
                if let existing = codeBlocks[identity] { return existing }
                let box = Self.fullWidthBlock()
                box.backgroundColor = style.codeBackground
                box.setWidth(style.baseSize * 0.6, type: .absoluteValueType, for: .padding)
                // Paragraph spacing does not reach outside a box; margins keep it off its neighbours.
                box.setWidth(style.baseSize * 0.4, type: .absoluteValueType, for: .margin, edge: .minY)
                box.setWidth(style.baseSize * 0.6, type: .absoluteValueType, for: .margin, edge: .maxY)
                codeBlocks[identity] = box
                return box
            }
            if let cell = tableCell(for: block) { return cell }
            // A quote gets a bar down its left side.
            if let quote = block.components.first(where: { if case .blockQuote = $0.kind { return true }; return false }) {
                if let existing = codeBlocks[quote.identity] { return existing }
                let bar = Self.fullWidthBlock()
                bar.setWidth(3, type: .absoluteValueType, for: .border, edge: .minX)
                bar.setBorderColor(style.borderColor, for: .minX)
                bar.setWidth(style.baseSize * 0.7, type: .absoluteValueType, for: .padding, edge: .minX)
                codeBlocks[quote.identity] = bar
                return bar
            }
            return nil
        }

        /// An NSTextBlock with no width set shrinks to one character wide.
        private static func fullWidthBlock() -> NSTextBlock {
            let box = NSTextBlock()
            box.setValue(100, type: .percentageValueType, for: .width)
            return box
        }

        private mutating func tableCell(for block: PresentationIntent) -> NSTextTableBlock? {
            guard let cell = Self.cellComponent(block), case .tableCell(let column) = cell.kind,
                  let table = block.components.first(where: { if case .table = $0.kind { return true }; return false }),
                  case .table(let columns) = table.kind else { return nil }
            let row: Int
            let isHeader: Bool
            if let rowComponent = block.components.first(where: {
                switch $0.kind {
                case .tableRow, .tableHeaderRow: return true
                default: return false
                }
            }) {
                switch rowComponent.kind {
                case .tableRow(let index): row = index; isHeader = false
                default: row = 0; isHeader = true
                }
            } else {
                row = 0; isHeader = false
            }
            let textTable: NSTextTable
            if let existing = tables[table.identity] {
                textTable = existing
            } else {
                textTable = NSTextTable()
                textTable.numberOfColumns = max(columns.count, 1)
                textTable.collapsesBorders = true
                textTable.hidesEmptyCells = false
                tables[table.identity] = textTable
            }
            let textBlock = NSTextTableBlock(table: textTable, startingRow: row, rowSpan: 1,
                                             startingColumn: column, columnSpan: 1)
            textBlock.setWidth(0.5, type: .absoluteValueType, for: .border)
            textBlock.setBorderColor(style.borderColor)
            textBlock.setWidth(style.baseSize * 0.4, type: .absoluteValueType, for: .padding)
            if isHeader { textBlock.backgroundColor = style.codeBackground }
            return textBlock
        }
        #else
        private func textBlock(for block: PresentationIntent) -> Int? { nil }
        #endif

        // MARK: Fonts and colors

        private func font(block: PresentationIntent?, inline: InlinePresentationIntent) -> MarkdownFont {
            let isCodeBlock = Self.kind(of: block, matching: { if case .codeBlock = $0 { return true }; return false }) != nil
            if isCodeBlock || inline.contains(.code) {
                return MarkdownFont.monospacedSystemFont(ofSize: style.baseSize * 0.92, weight: .regular)
            }
            var size = style.baseSize
            var bold = inline.contains(.stronglyEmphasized)
            if case .header(let level) = block?.components.first?.kind {
                size = style.baseSize * Self.headerScale(level)
                bold = true
            }
            if Self.cellComponent(block) != nil,
               block?.components.contains(where: { if case .tableHeaderRow = $0.kind { return true }; return false }) == true {
                bold = true
            }
            return Self.font(size: size, bold: bold, italic: inline.contains(.emphasized))
        }

        private func color(block: PresentationIntent?) -> MarkdownColor {
            guard let block else { return style.textColor }
            if block.components.contains(where: { if case .blockQuote = $0.kind { return true }; return false }) {
                return style.secondaryColor
            }
            if case .thematicBreak = block.components.first?.kind { return style.secondaryColor }
            return style.textColor
        }

        static func headerScale(_ level: Int) -> CGFloat {
            switch level {
            case 1: return 1.6
            case 2: return 1.35
            case 3: return 1.15
            default: return 1.0
            }
        }

        static func font(size: CGFloat, bold: Bool, italic: Bool) -> MarkdownFont {
            let base = MarkdownFont.systemFont(ofSize: size, weight: bold ? .semibold : .regular)
            guard italic else { return base }
            #if os(iOS)
            guard let descriptor = base.fontDescriptor.withSymbolicTraits(.traitItalic) else { return base }
            return UIFont(descriptor: descriptor, size: size)
            #else
            let descriptor = base.fontDescriptor.withSymbolicTraits(.italic)
            return NSFont(descriptor: descriptor, size: size) ?? base
            #endif
        }

        // MARK: Links

        /// Bare web addresses in prose, the way plain messages already show them.
        private func addDetectedLinks() {
            for link in LinkDetector.links(in: output.string) {
                var alreadyLinked = false
                var inCode = false
                output.enumerateAttributes(in: link.range) { attributes, _, _ in
                    if attributes[.link] != nil { alreadyLinked = true }
                    if let font = attributes[.font] as? MarkdownFont, Self.isMonospaced(font) { inCode = true }
                }
                if !alreadyLinked, !inCode { output.addAttribute(.link, value: link.url, range: link.range) }
            }
        }

        static func isMonospaced(_ font: MarkdownFont) -> Bool {
            #if os(iOS)
            return font.fontDescriptor.symbolicTraits.contains(.traitMonoSpace)
            #else
            return font.fontDescriptor.symbolicTraits.contains(.monoSpace)
            #endif
        }

        // MARK: Intent helpers

        static func kind(of block: PresentationIntent?,
                         matching predicate: (PresentationIntent.Kind) -> Bool) -> PresentationIntent.IntentType? {
            block?.components.first(where: { predicate($0.kind) })
        }

        static func listDepth(_ block: PresentationIntent) -> Int {
            block.components.filter {
                switch $0.kind {
                case .orderedList, .unorderedList: return true
                default: return false
                }
            }.count
        }

        static func innermostListItem(_ block: PresentationIntent) -> Int? {
            block.components.first(where: { if case .listItem = $0.kind { return true }; return false })?.identity
        }

        static func sharesList(_ a: PresentationIntent, _ b: PresentationIntent) -> Bool {
            let lists: (PresentationIntent) -> Set<Int> = { intent in
                Set(intent.components.compactMap {
                    switch $0.kind {
                    case .orderedList, .unorderedList: return $0.identity
                    default: return nil
                    }
                })
            }
            return !lists(a).isDisjoint(with: lists(b))
        }

        static func tableIdentity(_ block: PresentationIntent) -> Int? {
            block.components.first(where: { if case .table = $0.kind { return true }; return false })?.identity
        }
    }
}
