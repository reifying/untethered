// SpeechVocabularyTests.swift
// The vocabulary learned from the sessions for speech recognition (SpeechVocabulary) and the
// store that reads it from Core Data (SpeechVocabularyStore).

import XCTest
import CoreData
@testable import VoiceCode

final class SpeechVocabularyTests: XCTestCase {
    /// A tiny dictionary standing in for the system spell checker.
    private let everyday: Set<String> = [
        "the", "fix", "client", "test", "tests", "run", "please", "open", "file", "server",
        "reconnect", "backend", "note", "done", "make", "and", "check", "voice", "code",
    ]
    private func isEveryday(_ word: String) -> Bool { everyday.contains(word) }

    private func sample(_ text: String, _ source: SpeechVocabulary.Source, _ group: String) -> SpeechVocabulary.Sample {
        .init(text: text, source: source, group: group)
    }

    private func learn(_ samples: [SpeechVocabulary.Sample], limit: Int = 50) -> [String] {
        SpeechVocabulary.learn(from: samples, limit: limit, isEverydayWord: isEveryday).map(\.text)
    }

    // MARK: - Words

    func testIdentifiersAreSplitAndExtensionsDropped() {
        XCTAssertEqual(SpeechVocabulary.candidateWords(in: "Open VoiceInputManager.swift and server.clj"),
                       ["Open", "VoiceInputManager", "and", "server"])
    }

    func testPathsHyphensAndUnderscoresSplit() {
        XCTAssertEqual(SpeechVocabulary.candidateWords(in: "backend/src/voice_code clojure-mcp"),
                       ["backend", "src", "voice", "code", "clojure", "mcp"])
    }

    func testWebAddressesNumbersAndHashesAreNotWords() {
        XCTAssertEqual(SpeechVocabulary.candidateWords(in: "see https://github.com/x/y commit 4c2de319 at 8080 ok"),
                       ["see", "commit"])
    }

    func testAWordCutOffByTruncationIsDropped() {
        XCTAssertEqual(SpeechVocabulary.candidateWords(in: "review the mckesso..."), ["review", "the"])
        XCTAssertEqual(SpeechVocabulary.candidateWords(in: "…kesson release"), ["release"])
        XCTAssertEqual(SpeechVocabulary.candidateWords(in: "fix workflo…"), ["fix"])
    }

    func testWordsAroundTheBackendsTruncationMarkerAreDropped() {
        XCTAssertEqual(SpeechVocabulary.candidateWords(in: "start of mcke\n\n... [truncated ~4 KB] ...\n\nsson end"),
                       ["start", "end"], "the cut words and the marker's own word are dropped")
    }

    func testPathsInBackticksAreSkipped() {
        XCTAssertEqual(SpeechVocabulary.candidateWords(in: "see `/Users/travisbrown/code` and (~/code/x)"), ["see", "and"])
    }

    func testContractionsAreNotSplitIntoFragments() {
        XCTAssertEqual(SpeechVocabulary.candidateWords(in: "it doesn't and didn’t work"), ["and", "work"])
    }

    func testAbsolutePathsAndIdsAreSkipped() {
        XCTAssertEqual(SpeechVocabulary.candidateWords(in: "/Users/travisbrown/code ~/code/mono toolu_016tKEZhMgs6UfD4 BlueParrott"),
                       ["BlueParrott"])
    }

    func testShortWordsWithDigitsSurvive() {
        XCTAssertEqual(SpeechVocabulary.candidateWords(in: "JBoss8 on jb7"), ["JBoss8", "jb7"])
    }

    func testPrefixCutsAtASpace() {
        XCTAssertEqual(SpeechVocabulary.prefix("alpha beta gamma", limit: 13), "alpha beta")
        XCTAssertEqual(SpeechVocabulary.prefix("short", limit: 10), "short")
    }

    func testCodeCamelCaseIsNotDistinctiveButBrandNamesAre() {
        for word in ["getName", "toString", "assertTrue", "otherDescription"] {
            XCTAssertFalse(SpeechVocabulary.isDistinctive(word, isEverydayWord: isEveryday), word)
        }
        for word in ["iOS", "macOS", "nREPL", "iPhone", "HashMap", "WebSocket"] {
            XCTAssertTrue(SpeechVocabulary.isDistinctive(word, isEverydayWord: isEveryday), word)
        }
    }

    func testThreeLowercaseLettersAreNotLearned() {
        XCTAssertFalse(SpeechVocabulary.isDistinctive("tes", isEverydayWord: isEveryday))
        XCTAssertFalse(SpeechVocabulary.isDistinctive("mck", isEverydayWord: isEveryday))
        XCTAssertTrue(SpeechVocabulary.isDistinctive("JVM", isEverydayWord: isEveryday))
    }

    func testNewRulesMakeAnOldListStale() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "SpeechVocabularyTests-\(UUID())"))
        let store = SpeechVocabularyStore(defaults: defaults)
        let now = Date()
        store.store(["nREPL"], at: now.addingTimeInterval(-60))
        defaults.set(SpeechVocabulary.rulesVersion - 1, forKey: "speechVocabularyRulesVersion")

        store.refreshIfStale(persistence: PersistenceController(inMemory: true), now: now)

        XCTAssertTrue(store.isLearning, "a list learned under older rules is learned again")
    }

    func testDistinctiveWords() {
        XCTAssertTrue(SpeechVocabulary.isDistinctive("nREPL", isEverydayWord: isEveryday))
        XCTAssertTrue(SpeechVocabulary.isDistinctive("SwiftUI", isEverydayWord: isEveryday))
        XCTAssertTrue(SpeechVocabulary.isDistinctive("BlueParrott", isEverydayWord: isEveryday))
        XCTAssertTrue(SpeechVocabulary.isDistinctive("CIMS", isEverydayWord: isEveryday))
        XCTAssertTrue(SpeechVocabulary.isDistinctive("tmux", isEverydayWord: isEveryday))
        XCTAssertFalse(SpeechVocabulary.isDistinctive("client", isEverydayWord: isEveryday))
        XCTAssertFalse(SpeechVocabulary.isDistinctive("Client", isEverydayWord: isEveryday),
                       "a capital at the start of a sentence does not make a name")
        XCTAssertFalse(SpeechVocabulary.isDistinctive("NOTE", isEverydayWord: isEveryday),
                       "an everyday word in capitals is not an acronym")
        XCTAssertFalse(SpeechVocabulary.isDistinctive("gonna", isEverydayWord: isEveryday))
    }

    // MARK: - Learning

    func testWordsUsedAcrossSessionsAreLearned() {
        let learned = learn([
            sample("Restart the nREPL and run tmux", .reply, "a"),
            sample("The nREPL is up; tmux window ready", .reply, "b"),
            sample("nREPL and tmux again", .reply, "c"),
        ])
        XCTAssertEqual(Set(learned), ["nREPL", "tmux"])
    }

    func testOnePassingMentionInTwoRepliesIsNotEnough() {
        XCTAssertEqual(learn([sample("the Wombat", .reply, "a"), sample("a Wombat", .reply, "b")]), [])
    }

    func testAWordUsedOnlyInOneSessionsRepliesIsNotLearned() {
        // A function name repeated all through one session's replies is that session's code.
        let learned = learn([
            sample("handleReconnectionTick handleReconnectionTick handleReconnectionTick", .reply, "a"),
            sample("handleReconnectionTick again", .reply, "a"),
        ])
        XCTAssertEqual(learned, [])
    }

    func testSessionAndFolderNamesAreLearnedOnTheirOwn() {
        XCTAssertEqual(learn([sample("Untethered", .name, "a")]), ["Untethered"])
    }

    func testOwnPromptsCount() {
        XCTAssertEqual(learn([sample("check Kokoro", .prompt, "a"), sample("Kokoro again", .prompt, "a")]),
                       ["Kokoro"])
    }

    func testEverydayWordsAreNotLearned() {
        let learned = learn([
            sample("please fix the client test", .prompt, "a"),
            sample("please fix the client test", .prompt, "b"),
        ])
        XCTAssertEqual(learned, [])
    }

    func testMostUsualSpellingIsKept() {
        let learned = learn([
            sample("Clojure", .reply, "a"), sample("Clojure", .reply, "b"),
            sample("clojure", .reply, "c"), sample("Clojure", .reply, "d"),
        ])
        XCTAssertEqual(learned, ["Clojure"])
    }

    func testCapitalisedSpellingBeatsTheLowercaseFormOfPaths() {
        XCTAssertEqual(SpeechVocabulary.preferredSpelling(["mckesson": 9, "McKesson": 3]), "McKesson")
        XCTAssertEqual(SpeechVocabulary.preferredSpelling(["mckesson": 10, "McKesson": 3]), "mckesson",
                       "a rare capitalised form does not win")
        XCTAssertEqual(SpeechVocabulary.preferredSpelling(["tmux": 5]), "tmux")
    }

    func testBestTermsComeFirstAndTheLimitHolds() {
        var samples: [SpeechVocabulary.Sample] = []
        for session in 0..<6 { samples.append(sample("Kokoro", .reply, "k\(session)")) }
        for session in 0..<3 { samples.append(sample("Parakeet", .reply, "p\(session)")) }
        for session in 0..<2 { samples.append(sample("Bark", .reply, "b\(session)")) }
        XCTAssertEqual(learn(samples, limit: 2), ["Kokoro", "Parakeet"])
    }

    func testOneSessionCannotOutweighManyByRepetition() {
        var samples = [sample(String(repeating: "Wombat ", count: 50), .reply, "a"),
                       sample("Wombat", .reply, "b")]
        for session in 0..<4 { samples.append(sample("Kokoro", .reply, "k\(session)")) }
        XCTAssertEqual(learn(samples).first, "Kokoro")
    }

    // MARK: - Store

    func testStoreReadsRepliesPromptsAndNames() throws {
        let persistence = PersistenceController(inMemory: true)
        let context = persistence.container.viewContext
        let session = CDBackendSession(context: context)
        session.id = UUID()
        session.backendName = "Kokoro voice"
        session.workingDirectory = "/Users/me/code/untethered"
        session.lastModified = Date()
        for (role, text) in [("user", "check the nREPL"), ("assistant", "The nREPL is running")] {
            let message = CDMessage(context: context)
            message.id = UUID()
            message.sessionId = session.id
            message.role = role
            message.text = text
            message.timestamp = Date()
            message.messageStatus = .confirmed
        }
        try context.save()

        let samples = SpeechVocabularyStore.samples(in: context)

        XCTAssertTrue(samples.contains { $0.source == .prompt && $0.text == "check the nREPL" })
        XCTAssertTrue(samples.contains { $0.source == .reply && $0.text == "The nREPL is running" })
        XCTAssertTrue(samples.contains { $0.source == .prompt && $0.text == "Kokoro voice" },
                      "a session name is made from its first prompt")
        XCTAssertTrue(samples.contains { $0.source == .name && $0.text == "untethered" })
        XCTAssertTrue(samples.allSatisfy { $0.group == session.id.uuidString })
    }

    func testStoreKeepsTermsAcrossLaunches() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "SpeechVocabularyTests-\(UUID())"))
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        SpeechVocabularyStore(defaults: defaults).store(["nREPL", "tmux"], at: date)

        let reopened = SpeechVocabularyStore(defaults: defaults)

        XCTAssertEqual(reopened.terms, ["nREPL", "tmux"])
        XCTAssertEqual(reopened.updatedAt, date)
    }

    func testAppleGetsAtMostItsLimit() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "SpeechVocabularyTests-\(UUID())"))
        let store = SpeechVocabularyStore(defaults: defaults)
        store.store((0..<200).map { "term\($0)" }, at: Date())
        XCTAssertEqual(store.appleContextualStrings.count, SpeechVocabularyStore.maxAppleTerms)
        XCTAssertEqual(store.appleContextualStrings.first, "term0")
    }

    func testFreshTermsAreNotLearnedAgain() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "SpeechVocabularyTests-\(UUID())"))
        let store = SpeechVocabularyStore(defaults: defaults)
        let now = Date()
        store.store(["nREPL"], at: now.addingTimeInterval(-60))

        store.refreshIfStale(persistence: PersistenceController(inMemory: true), now: now)

        XCTAssertFalse(store.isLearning)
        XCTAssertEqual(store.terms, ["nREPL"])
    }

    func testEverydayWordsUseTheSystemSpellChecker() {
        let everyday = SpeechVocabularyStore.everydayWords(among: ["reconnect", "window", "nrepl", "kokoro"])
        XCTAssertTrue(everyday.contains("window"))
        XCTAssertFalse(everyday.contains("nrepl"))
    }

    func testSpellCheckInBatchesCoversEveryWord() {
        let words = (0..<(SpeechVocabularyStore.spellCheckBatch * 2 + 5)).map { "zzqx\($0)" } + ["window"]
        let done = expectation(description: "checked")
        var result: Set<String> = []
        SpeechVocabularyStore.everydayWordsInBatches(words) { result = $0; done.fulfill() }
        wait(for: [done], timeout: 10)
        XCTAssertEqual(result, ["window"])
    }

    func testLearningFromTheStoreEndToEnd() throws {
        let persistence = PersistenceController(inMemory: true)
        let context = persistence.container.viewContext
        for index in 0..<3 {
            let message = CDMessage(context: context)
            message.id = UUID()
            message.sessionId = UUID()
            message.role = "assistant"
            message.text = "Restarted the nREPL in session \(index)"
            message.timestamp = Date()
            message.messageStatus = .confirmed
        }
        try context.save()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "SpeechVocabularyTests-\(UUID())"))
        let store = SpeechVocabularyStore(defaults: defaults)
        let learned = expectation(description: "learned")

        store.learn(persistence: persistence) { _ in learned.fulfill() }
        wait(for: [learned], timeout: 10)

        XCTAssertTrue(store.terms.contains("nREPL"), "\(store.terms)")
        XCTAssertFalse(store.terms.contains("Restarted"))
        XCTAssertNotNil(store.updatedAt)
    }
}
