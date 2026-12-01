// MarkdownRendererTests.swift
// The full-message view renders a message's Markdown into an attributed string for a
// selectable text view. These tests read the attributes back to check each construct.

import XCTest
@testable import VoiceCode
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

final class MarkdownRendererTests: XCTestCase {
    private let baseSize: CGFloat = 14

    private func render(_ markdown: String) -> NSAttributedString {
        #if os(iOS)
        let color = UIColor.label
        #else
        let color = NSColor.labelColor
        #endif
        return MarkdownRenderer.render(markdown, style: .standard(baseSize: baseSize, textColor: color))
    }

    private func range(of substring: String, in text: NSAttributedString,
                       file: StaticString = #filePath, line: UInt = #line) -> NSRange {
        let found = (text.string as NSString).range(of: substring)
        XCTAssertNotEqual(found.location, NSNotFound, "'\(substring)' not in rendered text: \(text.string.debugDescription)", file: file, line: line)
        return found
    }

    private func font(of substring: String, in text: NSAttributedString,
                      file: StaticString = #filePath, line: UInt = #line) -> MarkdownFont? {
        let found = range(of: substring, in: text, file: file, line: line)
        guard found.location != NSNotFound else { return nil }
        return text.attribute(.font, at: found.location, effectiveRange: nil) as? MarkdownFont
    }

    private func paragraphStyle(of substring: String, in text: NSAttributedString) -> NSParagraphStyle? {
        let found = range(of: substring, in: text)
        guard found.location != NSNotFound else { return nil }
        return text.attribute(.paragraphStyle, at: found.location, effectiveRange: nil) as? NSParagraphStyle
    }

    private func isBold(_ font: MarkdownFont?) -> Bool {
        guard let font else { return false }
        #if os(iOS)
        if font.fontDescriptor.symbolicTraits.contains(.traitBold) { return true }
        #else
        if font.fontDescriptor.symbolicTraits.contains(.bold) { return true }
        #endif
        // Semibold system fonts don't always report the bold trait; read the weight.
        let traits = font.fontDescriptor.object(forKey: .traits) as? [MarkdownFontDescriptorTraitKey: Any]
        let weight = traits?[.weight] as? CGFloat ?? 0
        return weight >= MarkdownFont.Weight.semibold.rawValue - 0.01
    }

    private func isItalic(_ font: MarkdownFont?) -> Bool {
        guard let font else { return false }
        #if os(iOS)
        return font.fontDescriptor.symbolicTraits.contains(.traitItalic)
        #else
        return font.fontDescriptor.symbolicTraits.contains(.italic)
        #endif
    }

    private func isMonospaced(_ font: MarkdownFont?) -> Bool {
        guard let font else { return false }
        #if os(iOS)
        return font.fontDescriptor.symbolicTraits.contains(.traitMonoSpace)
        #else
        return font.fontDescriptor.symbolicTraits.contains(.monoSpace)
        #endif
    }

    // MARK: - Text

    func testPlainTextIsUnchanged() {
        let rendered = render("Just a sentence with no formatting.")
        XCTAssertEqual(rendered.string, "Just a sentence with no formatting.")
        XCTAssertEqual(font(of: "Just", in: rendered)?.pointSize, baseSize)
    }

    func testMarkupCharactersAreRemoved() {
        let rendered = render("Some **bold**, *italic*, `code` and ~~struck~~ text.")
        XCTAssertEqual(rendered.string, "Some bold, italic, code and struck text.")
    }

    func testParagraphsAreSeparatedByOneNewlineWithSpacing() {
        let rendered = render("First paragraph.\n\nSecond paragraph.")
        XCTAssertEqual(rendered.string, "First paragraph.\nSecond paragraph.")
        XCTAssertGreaterThan(paragraphStyle(of: "First", in: rendered)?.paragraphSpacing ?? 0, 0,
                             "a paragraph gap is drawn as spacing, not as an empty line")
    }

    func testSingleNewlinesStayLineBreaks() {
        let rendered = render("line one\nline two")
        XCTAssertEqual(rendered.string, "line one\nline two")
    }

    // MARK: - Inline styles

    func testBoldItalicAndCode() {
        let rendered = render("Some **bold**, *italic* and `code`.")
        XCTAssertTrue(isBold(font(of: "bold", in: rendered)))
        XCTAssertFalse(isBold(font(of: "Some", in: rendered)))
        XCTAssertTrue(isItalic(font(of: "italic", in: rendered)))
        XCTAssertTrue(isMonospaced(font(of: "code", in: rendered)))
        XCTAssertNotNil(rendered.attribute(.backgroundColor, at: range(of: "code", in: rendered).location, effectiveRange: nil))
    }

    func testStrikethrough() {
        let rendered = render("~~gone~~ kept")
        let style = rendered.attribute(.strikethroughStyle, at: range(of: "gone", in: rendered).location, effectiveRange: nil) as? Int
        XCTAssertEqual(style, NSUnderlineStyle.single.rawValue)
        XCTAssertNil(rendered.attribute(.strikethroughStyle, at: range(of: "kept", in: rendered).location, effectiveRange: nil))
    }

    // MARK: - Headings

    func testHeadingsAreBoldAndLargerByLevel() {
        let rendered = render("# One\n\n## Two\n\n### Three\n\nBody")
        XCTAssertEqual(rendered.string, "One\nTwo\nThree\nBody")
        let one = font(of: "One", in: rendered)
        let two = font(of: "Two", in: rendered)
        let three = font(of: "Three", in: rendered)
        XCTAssertTrue(isBold(one))
        XCTAssertGreaterThan(one?.pointSize ?? 0, two?.pointSize ?? 0)
        XCTAssertGreaterThan(two?.pointSize ?? 0, three?.pointSize ?? 0)
        XCTAssertGreaterThan(three?.pointSize ?? 0, baseSize)
        XCTAssertEqual(font(of: "Body", in: rendered)?.pointSize, baseSize)
    }

    // MARK: - Lists

    func testUnorderedListGetsBullets() {
        let rendered = render("- apple\n- pear")
        XCTAssertEqual(rendered.string, "•\tapple\n•\tpear")
    }

    func testOrderedListKeepsItsNumbers() {
        let rendered = render("1. first\n2. second\n3. third")
        XCTAssertEqual(rendered.string, "1.\tfirst\n2.\tsecond\n3.\tthird")
    }

    func testNestedListIsIndentedFurther() {
        let rendered = render("- outer\n  - inner")
        XCTAssertEqual(rendered.string, "•\touter\n◦\tinner")
        let outer = paragraphStyle(of: "outer", in: rendered)
        let inner = paragraphStyle(of: "inner", in: rendered)
        XCTAssertGreaterThan(inner?.headIndent ?? 0, outer?.headIndent ?? 0)
        XCTAssertGreaterThan(inner?.firstLineHeadIndent ?? 0, outer?.firstLineHeadIndent ?? 0)
    }

    func testListItemTextWrapsUnderTheTextNotTheBullet() {
        let rendered = render("- item")
        let style = paragraphStyle(of: "item", in: rendered)
        XCTAssertGreaterThan(style?.headIndent ?? 0, style?.firstLineHeadIndent ?? 0)
    }

    func testLineBreakInsideListItemLinesUpWithItsText() {
        let rendered = render("- first line\n  second line")
        XCTAssertEqual(rendered.string, "•\tfirst line\nsecond line")
        let first = paragraphStyle(of: "first", in: rendered)
        let second = paragraphStyle(of: "second", in: rendered)
        XCTAssertEqual(second?.firstLineHeadIndent, first?.headIndent,
                       "a continuation line has no bullet, so it starts where the item's text does")
    }

    // MARK: - Code blocks

    func testCodeBlockKeepsItsLinesAndIsMonospaced() {
        let rendered = render("Before\n\n```swift\nlet x = 1\nlet y = 2\n```\n\nAfter")
        XCTAssertEqual(rendered.string, "Before\nlet x = 1\nlet y = 2\nAfter")
        XCTAssertTrue(isMonospaced(font(of: "let x", in: rendered)))
        XCTAssertTrue(isMonospaced(font(of: "let y", in: rendered)))
        XCTAssertFalse(isMonospaced(font(of: "After", in: rendered)))
        XCTAssertEqual(paragraphStyle(of: "let x", in: rendered)?.paragraphSpacing, 0,
                       "no gap between the lines of one code block")
    }

    func testMarkdownInsideCodeIsNotInterpreted() {
        let rendered = render("```\n**not bold** # not a heading\n```")
        XCTAssertEqual(rendered.string, "**not bold** # not a heading")
    }

    #if os(macOS)
    func testCodeBlockLinesShareOneShadedBox() {
        let rendered = render("```\none\ntwo\n```")
        let first = paragraphStyle(of: "one", in: rendered)?.textBlocks.first
        let second = paragraphStyle(of: "two", in: rendered)?.textBlocks.first
        XCTAssertNotNil(first)
        XCTAssertTrue(first === second, "both lines are in the same box")
        XCTAssertNotNil(first?.backgroundColor)
    }
    #endif

    // MARK: - Quotes and rules

    func testBlockQuoteIsSetOff() {
        let rendered = render("> quoted\n\nplain")
        XCTAssertEqual(rendered.string, "quoted\nplain")
        #if os(macOS)
        // The Mac draws a bar down the quote's left side.
        let bar = paragraphStyle(of: "quoted", in: rendered)?.textBlocks.first
        XCTAssertGreaterThan(bar?.width(for: .border, edge: .minX) ?? 0, 0)
        XCTAssertEqual(paragraphStyle(of: "plain", in: rendered)?.textBlocks.isEmpty, true)
        #else
        XCTAssertGreaterThan(paragraphStyle(of: "quoted", in: rendered)?.headIndent ?? 0,
                             paragraphStyle(of: "plain", in: rendered)?.headIndent ?? 0)
        #endif
    }

    #if os(macOS)
    func testBoxesFillTheWidth() {
        // An NSTextBlock with no width shrinks to one character and stacks its text vertically.
        let rendered = render("```\nmake test\n```\n\n> quoted")
        for text in ["make test", "quoted"] {
            let box = paragraphStyle(of: text, in: rendered)?.textBlocks.first
            XCTAssertEqual(box?.value(for: .width), 100, "\(text)")
            XCTAssertEqual(box?.valueType(for: .width), .percentageValueType, "\(text)")
        }
    }
    #endif

    func testThematicBreakIsShownCentered() {
        let rendered = render("above\n\n---\n\nbelow")
        let lines = rendered.string.components(separatedBy: "\n")
        XCTAssertEqual(lines.count, 3)
        XCTAssertEqual(lines.first, "above")
        XCTAssertEqual(lines.last, "below")
        XCTAssertEqual(paragraphStyle(of: lines[1], in: rendered)?.alignment, .center)
    }

    // MARK: - Links

    func testMarkdownLinkShowsItsTextAndOpensItsURL() {
        let rendered = render("See [the docs](https://example.com/docs).")
        XCTAssertEqual(rendered.string, "See the docs.")
        let link = rendered.attribute(.link, at: range(of: "the docs", in: rendered).location, effectiveRange: nil) as? URL
        XCTAssertEqual(link, URL(string: "https://example.com/docs"))
    }

    func testBareURLIsStillALink() {
        let rendered = render("Open https://example.com/page now")
        let link = rendered.attribute(.link, at: range(of: "https://example.com", in: rendered).location, effectiveRange: nil) as? URL
        XCTAssertEqual(link, URL(string: "https://example.com/page"))
    }

    func testURLInsideCodeIsNotALink() {
        let rendered = render("Run `curl https://example.com/api` here")
        XCTAssertNil(rendered.attribute(.link, at: range(of: "https://example.com", in: rendered).location, effectiveRange: nil))
    }

    // MARK: - Tables

    func testTableCellsAreAllShownAndTheHeaderIsBold() {
        let rendered = render("| Name | Size |\n|---|---|\n| a.txt | 12 |\n| b.txt | 30 |\n\nAfter")
        for cell in ["Name", "Size", "a.txt", "12", "b.txt", "30", "After"] {
            _ = range(of: cell, in: rendered)
        }
        XCTAssertTrue(isBold(font(of: "Name", in: rendered)))
        XCTAssertFalse(isBold(font(of: "a.txt", in: rendered)))
    }

    #if os(macOS)
    func testTableCellsAreLaidOutInOneTextTable() throws {
        let rendered = render("| A | B |\n|---|---|\n| 1 | 2 |")
        let cells = ["A", "B", "1", "2"].compactMap {
            paragraphStyle(of: $0, in: rendered)?.textBlocks.first as? NSTextTableBlock
        }
        XCTAssertEqual(cells.count, 4)
        let table = try XCTUnwrap(cells.first?.table)
        XCTAssertTrue(cells.allSatisfy { $0.table === table })
        XCTAssertEqual(table.numberOfColumns, 2)
        XCTAssertEqual(cells.map(\.startingColumn), [0, 1, 0, 1])
        XCTAssertEqual(cells.map(\.startingRow), [0, 0, 1, 1])
    }

    func testParagraphAfterATableIsNotInTheTable() {
        let rendered = render("| A |\n|---|\n| 1 |\n\nAfter")
        XCTAssertEqual(paragraphStyle(of: "After", in: rendered)?.textBlocks.isEmpty, true)
    }
    #endif

    // MARK: - A realistic reply

    func testTypicalAgentReply() {
        let reply = """
        ## Summary

        Fixed the **reconnect** bug in `VoiceCodeClient.swift`:

        1. Retry after the first failure
        2. Reset the backoff on success

        ```bash
        make test
        ```

        Details: https://example.com/pr/1
        """
        let rendered = render(reply)
        XCTAssertEqual(rendered.string, """
        Summary
        Fixed the reconnect bug in VoiceCodeClient.swift:
        1.\tRetry after the first failure
        2.\tReset the backoff on success
        make test
        Details: https://example.com/pr/1
        """)
        XCTAssertNotNil(rendered.attribute(.link, at: range(of: "https://example.com/pr/1", in: rendered).location, effectiveRange: nil))
    }

    func testEmptyTextRendersEmpty() {
        XCTAssertEqual(render("").string, "")
    }
}

#if os(iOS)
typealias MarkdownFontDescriptorTraitKey = UIFontDescriptor.TraitKey
#else
typealias MarkdownFontDescriptorTraitKey = NSFontDescriptor.TraitKey
#endif
