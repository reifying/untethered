// SpeechVocabulary.swift
// Learns the technical words Travis uses — project, tool, file and product names — from his own
// sessions, so speech recognition can be told to expect them.
//
// The best spellings come from the agents' replies: when he says "the nREPL" or "BlueParrott"
// the reply spells it right, while his own spoken prompts carry whatever the recognizer heard.
// Session names and folder names are his own words for his work and count the most.

import Foundation

enum SpeechVocabulary {
    /// Where a piece of text came from, and how much a word found in it counts.
    enum Source: Equatable {
        /// An agent's reply: spells the jargon right.
        case reply
        /// A prompt he sent (often recognized speech, so it can hold mistakes).
        case prompt
        /// A session or folder name he chose.
        case name

        var weight: Int {
            switch self {
            case .reply: return 1
            case .prompt: return 2
            case .name: return 5
            }
        }
    }

    struct Term: Equatable {
        let text: String
        let score: Int
    }

    /// One piece of text: a reply, a prompt or a name, and the session it belongs to.
    struct Sample {
        let text: String
        let source: Source
        /// Which session it came from. A word used across sessions is his vocabulary; a word
        /// used many times in one session is usually that session's code (a function name).
        let group: String
    }

    /// A word must score at least this to be learned, so one stray mention is not enough.
    /// A single session or folder name reaches it on its own.
    static let minimumScore = 3
    /// The most one session can add to a word's score, per source weight.
    static let perSessionCap = 2

    /// The most distinctive words in `samples`, best first, at most `limit`.
    ///
    /// A word counts when it is used in more than one session, or appears in something he
    /// wrote or named himself; each session adds at most `perSessionCap` mentions.
    ///
    /// - Parameter isEverydayWord: true for an ordinary dictionary word (lowercased), which a
    ///   recognizer already gets right and which is left out unless written in a way that marks
    ///   it as a name (internal capitals, all capitals).
    static func learn(from samples: [Sample],
                      limit: Int,
                      isEverydayWord: (String) -> Bool) -> [Term] {
        // word (lowercased) → session → (count, weight of its best source)
        var uses: [String: [String: (count: Int, weight: Int)]] = [:]
        /// Spellings seen for each lowercased word, with counts, to keep the most usual one.
        var spellings: [String: [String: Int]] = [:]
        var distinctiveCache: [String: Bool] = [:]
        for sample in samples {
            for word in candidateWords(in: sample.text) {
                let distinctive: Bool
                if let cached = distinctiveCache[word] {
                    distinctive = cached
                } else {
                    distinctive = isDistinctive(word, isEverydayWord: isEverydayWord)
                    distinctiveCache[word] = distinctive
                }
                guard distinctive else { continue }
                let key = word.lowercased()
                let previous = uses[key, default: [:]][sample.group] ?? (0, 0)
                uses[key, default: [:]][sample.group] = (previous.count + 1, max(previous.weight, sample.source.weight))
                spellings[key, default: [:]][word, default: 0] += 1
            }
        }
        var terms: [Term] = []
        for (key, sessions) in uses {
            let ownWords = sessions.values.contains { $0.weight > Source.reply.weight }
            guard sessions.count >= 2 || ownWords else { continue }
            let score = sessions.values.reduce(0) { $0 + min($1.count, perSessionCap) * $1.weight }
            guard score >= minimumScore,
                  let spelling = spellings[key]?.max(by: { a, b in
                      a.value != b.value ? a.value < b.value : a.key > b.key
                  })?.key else { continue }
            terms.append(Term(text: spelling, score: score))
        }
        return terms
            .sorted { a, b in a.score != b.score ? a.score > b.score : a.text < b.text }
            .prefix(limit)
            .map { $0 }
    }

    // MARK: - Words

    /// The words of `text` a person could say: identifiers split at dots, slashes, hyphens and
    /// underscores (`VoiceInputManager.swift` gives `VoiceInputManager`), web addresses and
    /// numbers dropped.
    static func candidateWords(in text: String) -> [String] {
        var words: [String] = []
        for token in text.split(whereSeparator: { $0.isWhitespace }) {
            let token = String(token)
            if token.contains("://") || token.hasPrefix("www.") { continue }
            let parts = token.split(whereSeparator: { !($0.isLetter || $0.isNumber) })
            for (index, part) in parts.enumerated() {
                let word = String(part)
                // A file extension is not something anyone says.
                if index == parts.count - 1, parts.count > 1, token.contains("."),
                   commonExtensions.contains(word.lowercased()) { continue }
                guard word.count >= 3, word.count <= 32,
                      word.contains(where: \.isLetter),
                      word.allSatisfy({ $0.isASCII }) else { continue }
                // Mostly digits (hashes, ids) are not words.
                let digits = word.filter(\.isNumber).count
                guard digits * 2 < word.count else { continue }
                words.append(word)
            }
        }
        return words
    }

    /// Worth teaching a recognizer: written as a name (`nREPL`, `SwiftUI`, `CIMS`), or not an
    /// everyday word (`tmux`, `clojure`, `worktree`).
    static func isDistinctive(_ word: String, isEverydayWord: (String) -> Bool) -> Bool {
        let lower = word.lowercased()
        if stopWords.contains(lower) { return false }
        if hasInternalCapital(word) { return true }
        if word.count <= 6, word.allSatisfy({ $0.isUppercase || $0.isNumber }) {
            // An acronym, unless it is just an everyday word shouted (NOTE, DONE).
            return !isEverydayWord(lower)
        }
        return !isEverydayWord(lower)
    }

    /// A capital after the first letter: camelCase, PascalCase with two humps, `iOS`, `nREPL`.
    static func hasInternalCapital(_ word: String) -> Bool {
        let letters = Array(word)
        guard letters.count > 1 else { return false }
        let rest = letters.dropFirst()
        guard rest.contains(where: \.isUppercase) else { return false }
        // All capitals is an acronym, handled separately.
        return rest.contains(where: \.isLowercase) || letters[0].isLowercase
    }

    private static let commonExtensions: Set<String> = [
        "swift", "clj", "cljs", "cljc", "edn", "md", "json", "yml", "yaml", "txt", "log", "py",
        "js", "ts", "tsx", "jsx", "java", "kt", "sh", "rb", "go", "rs", "html", "css", "xml",
        "plist", "png", "jpg", "pdf", "out", "sql", "toml", "lock", "csv", "jsonl", "xcodeproj",
    ]

    /// Words a dictionary may not know but that are too common to be worth boosting.
    private static let stopWords: Set<String> = [
        "the", "and", "for", "that", "this", "with", "you", "are", "was", "but", "not", "have",
        "okay", "yeah", "gonna", "wanna", "lets", "let's", "its", "it's", "dont", "don't", "thats",
        "i'm", "im", "ive", "i've", "can't", "cant", "won't", "isn't", "doesn't", "didn't",
        "todo", "etc", "e.g", "i.e", "nil", "null", "true", "false",
    ]
}
