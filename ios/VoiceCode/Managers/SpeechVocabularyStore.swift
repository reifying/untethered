// SpeechVocabularyStore.swift
// Keeps the vocabulary learned from Travis's sessions (see SpeechVocabulary) and hands it to
// speech recognition. Learned again at launch when it is more than a few hours old, and on
// request from Settings.

import Foundation
import CoreData
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

final class SpeechVocabularyStore: ObservableObject {
    static let shared = SpeechVocabularyStore()

    /// Most terms learned and kept. The on-device recognizer's boosting is tested up to ~230.
    static let maxTerms = 150
    /// Apple's recognizer takes a short list of contextual phrases.
    static let maxAppleTerms = 100
    /// Messages read per learning pass, newest first.
    static let maxMessages = 5000
    static let staleAfter: TimeInterval = 6 * 3600

    /// Learned terms, best first. Main queue.
    @Published private(set) var terms: [String]
    @Published private(set) var updatedAt: Date?
    @Published private(set) var isLearning = false

    private let defaults: UserDefaults
    private static let termsKey = "speechVocabularyTerms"
    private static let updatedKey = "speechVocabularyUpdatedAt"
    private static let rulesKey = "speechVocabularyRulesVersion"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        terms = defaults.stringArray(forKey: Self.termsKey) ?? []
        updatedAt = defaults.object(forKey: Self.updatedKey) as? Date
    }

    /// The terms for Apple's recognizer (`contextualStrings`).
    var appleContextualStrings: [String] { Array(terms.prefix(Self.maxAppleTerms)) }

    /// Learn again if the list is missing or old. Call at launch.
    func refreshIfStale(persistence: PersistenceController = .shared, now: Date = Date()) {
        let sameRules = defaults.integer(forKey: Self.rulesKey) == SpeechVocabulary.rulesVersion
        if sameRules, let updatedAt, now.timeIntervalSince(updatedAt) < Self.staleAfter, !terms.isEmpty { return }
        learn(persistence: persistence)
    }

    /// Read the sessions and learn the vocabulary again, off the main thread. `completion`
    /// runs on the main queue with the new terms.
    func learn(persistence: PersistenceController = .shared, completion: (([String]) -> Void)? = nil) {
        guard !isLearning else { return }
        isLearning = true
        let started = Date()
        let context = persistence.container.newBackgroundContext()
        context.perform { [weak self] in
            let samples = Self.samples(in: context)
            let candidates = Set(samples.flatMap { SpeechVocabulary.candidateWords(in: $0.text) }.map { $0.lowercased() })
            // The spell checker is used on the main queue only, a batch at a time so the
            // interface never waits long.
            Self.everydayWordsInBatches(Array(candidates)) { everyday in
                guard let self else { return }
                DispatchQueue.global(qos: .utility).async {
                    // The account name fills `ls -l` output and is never said.
                    let ignored = everyday.union([NSUserName().lowercased()])
                    let learned = SpeechVocabulary.learn(from: samples, limit: Self.maxTerms,
                                                         isEverydayWord: { ignored.contains($0) })
                    let words = learned.map(\.text)
                    DispatchQueue.main.async {
                        self.store(words, at: Date())
                        self.isLearning = false
                        let seconds = String(format: "%.2f", Date().timeIntervalSince(started))
                        LogManager.shared.log("Learned \(words.count) speech vocabulary terms from \(samples.count) texts (\(candidates.count) distinct words) in \(seconds)s; top: \(words.prefix(25).joined(separator: ", "))", category: "SpeechVocabulary")
                        completion?(words)
                    }
                }
            }
        }
    }

    func store(_ words: [String], at date: Date) {
        terms = words
        updatedAt = date
        defaults.set(words, forKey: Self.termsKey)
        defaults.set(date, forKey: Self.updatedKey)
        defaults.set(SpeechVocabulary.rulesVersion, forKey: Self.rulesKey)
    }

    // MARK: - Reading the sessions

    /// Replies, prompts and names from the local store. Runs on `context`'s queue.
    static func samples(in context: NSManagedObjectContext) -> [SpeechVocabulary.Sample] {
        var samples: [SpeechVocabulary.Sample] = []
        let messages = NSFetchRequest<CDMessage>(entityName: "CDMessage")
        messages.sortDescriptors = [NSSortDescriptor(key: "timestamp", ascending: false)]
        messages.fetchLimit = maxMessages
        do {
            for message in try context.fetch(messages) {
                // Long replies are mostly code and logs; their start says what they are about.
                let text = SpeechVocabulary.prefix(message.text, limit: 8000)
                let source: SpeechVocabulary.Source = message.role == "user" ? .prompt : .reply
                samples.append(.init(text: text, source: source, group: message.sessionId.uuidString))
            }
        } catch {
            LogManager.shared.log("SpeechVocabulary: could not read messages: \(error)", category: "SpeechVocabulary")
        }
        let sessions = NSFetchRequest<CDBackendSession>(entityName: "CDBackendSession")
        do {
            for session in try context.fetch(sessions) {
                // The session's name is made from its first prompt, so it counts as a prompt; the
                // folder is a name he chose.
                let group = session.id.uuidString
                samples.append(.init(text: session.backendName, source: .prompt, group: group))
                let folder = (session.workingDirectory as NSString).lastPathComponent
                samples.append(.init(text: folder, source: .name, group: group))
            }
        } catch {
            LogManager.shared.log("SpeechVocabulary: could not read sessions: \(error)", category: "SpeechVocabulary")
        }
        let named = NSFetchRequest<CDUserSession>(entityName: "CDUserSession")
        do {
            for session in try context.fetch(named) {
                guard let name = session.customName, !name.isEmpty else { continue }
                samples.append(.init(text: name, source: .name, group: session.id.uuidString))
            }
        } catch {
            LogManager.shared.log("SpeechVocabulary: could not read session names: \(error)", category: "SpeechVocabulary")
        }
        return samples
    }

    // MARK: - Everyday words

    static let spellCheckBatch = 400

    /// `everydayWords` over `words` in batches, one main-queue turn each; `completion` runs on
    /// the main queue.
    static func everydayWordsInBatches(_ words: [String], found: Set<String> = [],
                                       completion: @escaping (Set<String>) -> Void) {
        DispatchQueue.main.async {
            let batch = Set(words.prefix(spellCheckBatch))
            let all = found.union(everydayWords(among: batch))
            let rest = Array(words.dropFirst(spellCheckBatch))
            if rest.isEmpty {
                completion(all)
            } else {
                everydayWordsInBatches(rest, found: all, completion: completion)
            }
        }
    }

    /// Which of `words` (lowercased) the system spell checker knows. Main queue.
    static func everydayWords(among words: Set<String>) -> Set<String> {
        dispatchPrecondition(condition: .onQueue(.main))
        #if os(macOS)
        let checker = NSSpellChecker.shared
        return words.filter { word in
            checker.checkSpelling(of: word, startingAt: 0, language: "en", wrap: false,
                                  inSpellDocumentWithTag: 0, wordCount: nil).location == NSNotFound
        }
        #else
        let checker = UITextChecker()
        return words.filter { word in
            checker.rangeOfMisspelledWord(in: word, range: NSRange(location: 0, length: (word as NSString).length),
                                          startingAt: 0, wrap: false, language: "en_US").location == NSNotFound
        }
        #endif
    }
}
