// ReplySpeechTally.swift
// Counts, for one batch of newly stored assistant messages, how many will be read
// aloud and why the others will not. Pure: it decides nothing, it only words the
// log line, so that "a reply arrived and was never read" can be explained from the
// shared log alone.

import Foundation

struct ReplySpeechTally: Equatable {
    /// Passed every test: handed on to be read (or, for a session that is not the
    /// active one, to a notification).
    var eligible = 0
    /// Below the live boundary: treated as history that was already there.
    var belowBoundary = 0
    /// The live boundary has not been captured yet (it is 0), so nothing is read.
    /// A reply that lands before the first complete history reply goes this way.
    var boundaryNotSet = 0
    /// Already announced once this launch (the same message delivered again).
    var alreadyAnnounced = 0

    var newAssistantMessages: Int { eligible + belowBoundary + boundaryNotSet + alreadyAnnounced }

    /// One log line for the batch, or nil when it held no new assistant message.
    func note(sessionId: String, boundary: Int64, boundaryName: String, detail: String) -> String? {
        guard newAssistantMessages > 0 else { return nil }
        var skipped: [String] = []
        if belowBoundary > 0 { skipped.append("\(belowBoundary) below \(boundaryName)=\(boundary) (history)") }
        if boundaryNotSet > 0 { skipped.append("\(boundaryNotSet) because \(boundaryName) is not set yet") }
        if alreadyAnnounced > 0 { skipped.append("\(alreadyAnnounced) already announced") }
        let notRead = skipped.isEmpty ? "none held back" : "NOT read: " + skipped.joined(separator: ", ")
        return "🔈 session \(sessionId.lowercased()): \(newAssistantMessages) new assistant message(s), \(eligible) to read; \(notRead) (\(detail))"
    }

    /// The log line for replies that passed every test and were then dropped because
    /// the active session had changed by the time they reached the main queue.
    static func droppedAtSpeakTimeNote(count: Int, sessionId: UUID, activeNow: UUID?) -> String {
        "⚠️ \(count) reply(ies) for session \(sessionId.uuidString.lowercased()) NOT read: it was the active session when they arrived and is not now (active=\(activeNow?.uuidString.lowercased() ?? "none")). They are marked as announced, so they will not be read later either"
    }
}
