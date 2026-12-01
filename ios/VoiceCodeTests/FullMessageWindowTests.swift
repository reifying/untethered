// FullMessageWindowTests.swift
// On the Mac, "View Full" opens a message in its own window keyed by a
// FullMessageWindowValue, and the view inside picks plain or Markdown content
// through SelectableTextContent.

import XCTest
import CoreData
@testable import VoiceCode
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

final class FullMessageWindowTests: XCTestCase {
    private var persistenceController: PersistenceController!
    private var context: NSManagedObjectContext!

    override func setUpWithError() throws {
        persistenceController = PersistenceController(inMemory: true)
        context = persistenceController.container.viewContext
    }

    override func tearDownWithError() throws {
        persistenceController = nil
        context = nil
    }

    private func makeMessage(text: String) -> CDMessage {
        let message = CDMessage(context: context)
        message.id = UUID()
        message.sessionId = UUID()
        message.role = "assistant"
        message.text = text
        message.timestamp = Date()
        message.messageStatus = .confirmed
        return message
    }

    // MARK: - Window value

    func testTwoOpensOfTheSameMessageAreTheSameWindow() {
        let message = makeMessage(text: "hello")
        let first = FullMessageWindowValue(snapshot: MessageSnapshot(from: message))
        message.text = "hello, and more streamed in"
        let second = FullMessageWindowValue(snapshot: MessageSnapshot(from: message))

        XCTAssertNotEqual(first.snapshot.id, second.snapshot.id, "each snapshot gets its own presentation id")
        XCTAssertEqual(first, second, "same message, so the open window is brought forward, not duplicated")
        XCTAssertEqual(first.hashValue, second.hashValue)
    }

    func testDifferentMessagesAreDifferentWindows() {
        let first = FullMessageWindowValue(snapshot: MessageSnapshot(from: makeMessage(text: "same text")))
        let second = FullMessageWindowValue(snapshot: MessageSnapshot(from: makeMessage(text: "same text")))
        XCTAssertNotEqual(first, second)
    }

    func testWindowValueSurvivesEncoding() throws {
        let message = makeMessage(text: "# Heading\n\nbody")
        let value = FullMessageWindowValue(snapshot: MessageSnapshot(from: message))

        let decoded = try JSONDecoder().decode(FullMessageWindowValue.self, from: JSONEncoder().encode(value))

        XCTAssertEqual(decoded, value)
        XCTAssertEqual(decoded.snapshot.text, "# Heading\n\nbody")
        XCTAssertEqual(decoded.snapshot.sessionId, message.sessionId)
        XCTAssertEqual(decoded.snapshot.role, "assistant")
    }

    // MARK: - Content mode

    #if os(iOS)
    private let font = UIFont.systemFont(ofSize: 14)
    private let color = UIColor.label
    #else
    private let font = NSFont.systemFont(ofSize: 14)
    private let color = NSColor.labelColor
    #endif

    private func key(_ text: String, markdown: Bool, links: Bool) -> SelectableTextContent.Key {
        SelectableTextContent.Key(text: text, rendersMarkdown: markdown, detectsLinks: links,
                                  fontSize: 14, isMonospaced: false, color: color)
    }

    func testMarkdownModeRendersTheMarkdown() {
        let content = SelectableTextContent.make(key("**bold** text", markdown: true, links: true), font: font, color: color)
        XCTAssertEqual(content?.string, "bold text")
    }

    func testSourceModeShowsTheMarkdownAsWritten() {
        let content = SelectableTextContent.make(key("**bold** text", markdown: false, links: true), font: font, color: color)
        XCTAssertEqual(content?.string, "**bold** text")
    }

    func testPlainModeHasNoAttributedContent() {
        XCTAssertNil(SelectableTextContent.make(key("**bold** text", markdown: false, links: false), font: font, color: color))
    }

    func testKeyChangesWithTextOrMode() {
        XCTAssertEqual(key("a", markdown: true, links: true), key("a", markdown: true, links: true))
        XCTAssertNotEqual(key("a", markdown: true, links: true), key("ab", markdown: true, links: true))
        XCTAssertNotEqual(key("a", markdown: true, links: true), key("a", markdown: false, links: true))
    }
}
