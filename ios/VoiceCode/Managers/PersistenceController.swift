// PersistenceController.swift
// CoreData persistence stack management

import CoreData

class PersistenceController {
    static let shared: PersistenceController = {
        #if DEBUG
        // Debug/test-only: when a UI test passes -uiTestSeedLargeSession, run on
        // an isolated in-memory store seeded with a large conversation. This keeps
        // the autoscroll crash-guard UI test (AutoScrollCrashUITests) from touching
        // real on-disk data and gives it a clean, large backlog on every launch.
        // Production never passes the flag, so this branch never runs in the field.
        if TestingEnvironment.shouldSeedLargeSession || TestingEnvironment.shouldSeedLinkSession {
            let controller = PersistenceController(inMemory: true)
            if TestingEnvironment.shouldSeedLargeSession {
                controller.seedLargeSessionForUITesting()
            }
            if TestingEnvironment.shouldSeedLinkSession {
                controller.seedLinkSessionForUITesting()
            }
            return controller
        }
        #endif
        // The Mac unit tests run inside the app, in the app's own sandbox, so the
        // on-disk store here is the real one, with the user's sessions in it. Give a
        // test run a store of its own: tests then neither read real conversations
        // nor leave test sessions in the sidebar.
        if TestingEnvironment.isHostingUnitTests || TestingEnvironment.isUnitTesting {
            return PersistenceController(inMemory: true)
        }
        return PersistenceController()
    }()

    /// Shared managed object model to prevent multiple entity description conflicts during tests.
    /// CoreData requires a single NSManagedObjectModel instance per entity class. When multiple
    /// containers load different model instances, the @objc(EntityName) class mappings conflict,
    /// causing "+[Entity entity] Failed to find a unique match" errors.
    private static let sharedModel: NSManagedObjectModel = {
        // Use Bundle(for:) to find the model in the correct bundle, which works in both
        // the app context and test host context
        let bundle = Bundle(for: PersistenceController.self)
        guard let modelURL = bundle.url(forResource: "VoiceCode", withExtension: "momd") else {
            fatalError("Failed to find VoiceCode.momd in bundle \(bundle.bundlePath)")
        }
        guard let model = NSManagedObjectModel(contentsOf: modelURL) else {
            fatalError("Failed to load CoreData model from \(modelURL)")
        }
        return model
    }()

    /// Preview instance for SwiftUI previews
    static var preview: PersistenceController = {
        let controller = PersistenceController(inMemory: true)
        let viewContext = controller.container.viewContext

        // Create sample data for previews
        let session = CDBackendSession(context: viewContext)
        session.id = UUID()
        session.backendName = "Terminal: voice-code - 2025-10-17 14:30"
        session.workingDirectory = "~/projects/voice-code"
        session.lastModified = Date()
        session.messageCount = 2
        session.preview = "Hello! How can I help you?"

        let message1 = CDMessage(context: viewContext)
        message1.id = UUID()
        message1.sessionId = session.id
        message1.role = "user"
        message1.text = "Hello!"
        message1.timestamp = Date().addingTimeInterval(-60)
        message1.messageStatus = .confirmed
        message1.session = session

        let message2 = CDMessage(context: viewContext)
        message2.id = UUID()
        message2.sessionId = session.id
        message2.role = "assistant"
        message2.text = "Hello! How can I help you?"
        message2.timestamp = Date()
        message2.messageStatus = .confirmed
        message2.session = session

        do {
            try viewContext.save()
        } catch {
            LogManager.shared.log("Preview data creation failed: \(error.localizedDescription)", category: "Persistence")
        }

        return controller
    }()

    let container: NSPersistentContainer

    /// The store file and its -wal and -shm companions, with sizes, for the log.
    static func describeStoreFiles(_ storeURL: URL?) -> String {
        guard let storeURL = storeURL else { return "store files: no store URL" }
        let files = ["", "-wal", "-shm"].map { suffix -> String in
            let path = storeURL.path + suffix
            let name = storeURL.lastPathComponent + suffix
            guard FileManager.default.fileExists(atPath: path) else { return "\(name)=absent" }
            let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int
            return "\(name)=\(size.map { "\($0) bytes" } ?? "present")"
        }
        return "store files in \(storeURL.deletingLastPathComponent().path): " + files.joined(separator: ", ")
    }

    init(inMemory: Bool = false) {
        // Use shared model to prevent multiple entity description conflicts
        container = NSPersistentContainer(name: "VoiceCode", managedObjectModel: Self.sharedModel)

        if inMemory {
            container.persistentStoreDescriptions.first?.url = URL(fileURLWithPath: "/dev/null")
        } else {
            // Enable automatic lightweight migration
            let description = container.persistentStoreDescriptions.first
            description?.shouldInferMappingModelAutomatically = true
            description?.shouldMigrateStoreAutomatically = true
        }

        container.loadPersistentStores { description, error in
            if let error = error {
                LogManager.shared.log("CoreData failed to load: \(error.localizedDescription)", category: "Persistence")
                // The recovery below deletes the store for ANY load error, not only
                // a corrupt file. Record what the error was and what is about to go.
                let nsError = error as NSError
                LogManager.shared.log("⚠️ Store load error domain=\(nsError.domain) code=\(nsError.code) reason=\(nsError.userInfo["reason"] ?? nsError.userInfo[NSUnderlyingErrorKey] ?? "none") — the store will be DELETED and recreated empty. \(Self.describeStoreFiles(description.url ?? self.container.persistentStoreDescriptions.first?.url))", category: "Persistence")

                // Attempt recovery by deleting and recreating the store
                if let storeURL = self.container.persistentStoreDescriptions.first?.url {
                    LogManager.shared.log("Attempting to recover by deleting corrupt store...", category: "Persistence")

                    do {
                        try FileManager.default.removeItem(at: storeURL)
                        LogManager.shared.log("Deleted corrupt store, reloading...", category: "Persistence")
                        LogManager.shared.log("⚠️ After the delete (the -wal and -shm files are not removed with it): \(Self.describeStoreFiles(storeURL))", category: "Persistence")

                        // Attempt to reload after deletion
                        self.container.loadPersistentStores { recoveryDescription, recoveryError in
                            if let recoveryError = recoveryError {
                                LogManager.shared.log("Recovery failed: \(recoveryError.localizedDescription)", category: "Persistence")
                                // Cannot recover - show error to user but don't crash
                                DispatchQueue.main.async {
                                    // Note: @Published doesn't work on struct, but leaving for reference
                                    // In practice, app will function with in-memory store
                                }
                            } else {
                                LogManager.shared.log("Store recovered successfully: \(recoveryDescription.url?.path ?? "unknown")", category: "Persistence")
                            }
                        }
                    } catch {
                        LogManager.shared.log("Failed to delete corrupt store: \(error.localizedDescription)", category: "Persistence")
                        // Continue with in-memory store as fallback
                    }
                } else {
                    LogManager.shared.log("No store URL found for recovery", category: "Persistence")
                }
            } else {
                LogManager.shared.log("CoreData store loaded: \(description.url?.path ?? "unknown")", category: "Persistence")
            }
        }

        // Enable automatic merging of changes from parent context
        container.viewContext.automaticallyMergesChangesFromParent = true
        if !inMemory {
            // Once per launch, not per save: saves are far too frequent to log.
            LogManager.shared.log("View context merges every background save twice: automaticallyMergesChangesFromParent=true and the didSave observer below also calls mergeChanges. Not logged per save.", category: "Persistence")
        }

        // Set merge policy to prefer property-level changes
        container.viewContext.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy

        // Reset CDBackendSession.liveFromSeq + liveFromOffset across all
        // sessions on app launch. Both are TTS gate cursors — anything below
        // is treated as historical (do not speak). Persisted only so they
        // survive the is_complete:false / paginated subscribe chain within a
        // single app session; they must not leak across app launches or the
        // first subscribe reply after relaunch would misclassify messages as
        // live and read aloud hours-old transcripts.
        //
        // The `liveFromOffset = 0` reset is also load-bearing for the v6→v7
        // migration: the migration seeds `liveFromOffset = max(0, liveFromSeq
        // - 1)` so the field is non-negative on every row, but the value
        // would otherwise re-anchor the TTS boundary at a stale historical
        // point. The reset overwrites it back to 0 before the first v0.5.0
        // reply lands; `handleSessionHistoryPayload`'s `payload.nextOffset > 0`
        // gate then re-captures the boundary from the first non-empty reply.
        // See tmux-untethered-i2n (liveFromSeq) and §6 R1 (liveFromOffset).
        if !inMemory {
            // Chain reset → backfill so the backfill's fetch sees the
            // post-reset store (liveFromSeq=0, liveFromOffset=0). Running
            // them concurrently raced: backfill could fetch liveFromSeq=5
            // before the reset committed, then write a stale liveFromOffset
            // that survives until the first session_history reply.
            resetTTSGateCursorsOnAllSessions { [weak self] in
                self?.backfillV6ToV7OffsetsIfNeeded()
            }
        }
    }

    private func resetTTSGateCursorsOnAllSessions(then continuation: (() -> Void)? = nil) {
        let context = container.newBackgroundContext()
        context.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        context.perform {
            // NSBatchUpdateRequest skips the in-memory object graph and goes
            // straight to the store — much cheaper than fetching every row
            // when the user has hundreds of sessions.
            let batchUpdate = NSBatchUpdateRequest(entityName: "CDBackendSession")
            batchUpdate.propertiesToUpdate = [
                "liveFromSeq": Int64(0),
                "liveFromOffset": Int64(0)
            ]
            batchUpdate.resultType = .updatedObjectsCountResultType
            do {
                let result = try context.execute(batchUpdate) as? NSBatchUpdateResult
                if let count = result?.result as? Int, count > 0 {
                    LogManager.shared.log("Reset TTS gate cursors (liveFromSeq, liveFromOffset) on \(count) sessions for fresh app launch", category: "Persistence")
                }
            } catch {
                // Non-fatal: TTS gate falls back to "suppress all" behavior
                // until each session captures the cursors from its first
                // post-launch reply, which is correct (just slightly more
                // aggressive than intended).
                LogManager.shared.log("Failed to reset TTS gate cursors: \(error.localizedDescription)", category: "Persistence")
            }
            // Run continuation inside the same perform block so it observes
            // the batch update's effects on the store. Fires on the catch
            // path too: in practice a store corrupt enough to fail this
            // single-statement batch update will also fail the backfill's
            // fetch, and we'd rather attempt `lastOffsetMerged` seeding (to
            // avoid a full-history refetch next launch) than skip it. The
            // worst-case "reset fails, backfill succeeds" path leaves
            // `liveFromOffset` non-zero until the first reply re-captures
            // it — which is acceptable per the catch-block contract above.
            continuation?()
        }

        // CRITICAL: Ensure all CoreData merge notifications arrive on main queue
        // This prevents SwiftUI @FetchRequest updates from occurring on background threads
        // which would cause AttributeGraph crashes during rapid UI updates (typing/voice input)

        // Configure observer to merge background context saves on main thread
        // Using performAndWait to ensure synchronous merge - prevents race conditions
        // where @FetchRequest misses updates due to async scheduling delays
        NotificationCenter.default.addObserver(
            forName: .NSManagedObjectContextDidSave,
            object: nil,
            queue: .main
        ) { [weak container] notification in
            guard let container = container,
                  let context = notification.object as? NSManagedObjectContext,
                  context != container.viewContext,
                  context.persistentStoreCoordinator == container.viewContext.persistentStoreCoordinator else {
                return
            }

            // Merge changes synchronously on main thread
            // performAndWait is safe here since we're already on main queue and viewContext
            // uses main queue concurrency type - this ensures @FetchRequest sees updates immediately
            container.viewContext.performAndWait {
                container.viewContext.mergeChanges(fromContextDidSave: notification)
            }
        }
    }

    /// UserDefaults key marking the one-shot v6→v7 backfill as complete.
    /// Once set, the backfill never runs again — the v0.5.0 dispatch path
    /// owns `lastOffsetMerged`/`offset` from that point forward.
    static let v6ToV7BackfillCompleteKey = "VoiceCode.v6ToV7BackfillComplete"

    /// One-shot backfill that seeds the v0.5.0 offset fields from the v0.4.0
    /// seq fields. Lightweight migration adds the new columns with defaults
    /// (0/nil); without this backfill, every migrated session would subscribe
    /// `from_offset=0` and refetch full history (§6 R1).
    ///
    /// Mapping (§6 R1):
    ///   `CDBackendSession.lastOffsetMerged = max(0, nextSeq - 1)`
    ///   `CDBackendSession.liveFromOffset   = max(0, liveFromSeq - 1)`
    ///   `CDMessage.offset                  = max(0, seq - 1)`
    ///
    /// The `max(0, …)` clamp matters: `nextSeq == 0` means "never received a
    /// reply" (CoreData zero-init), and a bare `nextSeq - 1` would write -1
    /// which is illegal under v0.5.0 (offsets are non-negative). Clamping
    /// maps "never received" → "fresh subscribe from start" → server reads
    /// from offset 0, which is what we want.
    ///
    /// Gated by a UserDefaults sentinel so it runs exactly once per install.
    /// Idempotency-by-flag (rather than by value) protects against the
    /// edge case where v0.5.0 deliberately writes `lastOffsetMerged = 0` on
    /// a `file_replaced` recovery while `nextSeq > 0` lingers from before —
    /// a value-based guard would clobber the legitimate `0`.
    func backfillV6ToV7OffsetsIfNeeded(userDefaults: UserDefaults = .standard) {
        guard !userDefaults.bool(forKey: Self.v6ToV7BackfillCompleteKey) else {
            return
        }
        let context = container.newBackgroundContext()
        context.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        context.perform {
            do {
                let (sessions, messages) = try Self.backfillV6ToV7Offsets(in: context)
                if context.hasChanges {
                    try context.save()
                }
                userDefaults.set(true, forKey: Self.v6ToV7BackfillCompleteKey)
                LogManager.shared.log("v6→v7 backfill complete: updated \(sessions) sessions and \(messages) messages", category: "Persistence")
            } catch {
                // Leave the sentinel unset so the backfill retries next launch
                // — better an extra pass than a permanently-zero cursor that
                // would refetch every session's full history. Covers both
                // fetch failures (would otherwise silently mark complete) and
                // save failures.
                LogManager.shared.log("v6→v7 backfill failed (will retry next launch): \(error.localizedDescription)", category: "Persistence")
            }
        }
    }

    /// Pure per-context backfill: maps `nextSeq → lastOffsetMerged`,
    /// `liveFromSeq → liveFromOffset`, `seq → offset` using the
    /// `max(0, oldField - 1)` rule. Static so tests can drive it against any
    /// context without spinning up a controller. Returns counts of rows
    /// updated for logging. Throws on fetch failure so the caller can leave
    /// the sentinel unset and retry next launch.
    @discardableResult
    static func backfillV6ToV7Offsets(in context: NSManagedObjectContext) throws -> (sessions: Int, messages: Int) {
        var updatedSessions = 0
        let sessionRequest = NSFetchRequest<CDBackendSession>(entityName: "CDBackendSession")
        let sessions = try context.fetch(sessionRequest)
        for session in sessions {
            var changed = false
            if session.lastOffsetMerged == 0 && session.nextSeq > 0 {
                session.lastOffsetMerged = max(0, session.nextSeq - 1)
                changed = true
            }
            if session.liveFromOffset == 0 && session.liveFromSeq > 0 {
                session.liveFromOffset = max(0, session.liveFromSeq - 1)
                changed = true
            }
            if changed { updatedSessions += 1 }
        }

        let messageRequest = NSFetchRequest<CDMessage>(entityName: "CDMessage")
        // Only the rows that actually need updating — saves a write on every
        // pre-seq legacy row that has seq=0 already.
        messageRequest.predicate = NSPredicate(format: "offset == 0 AND seq > 0")
        let messages = try context.fetch(messageRequest)
        for message in messages {
            message.offset = max(0, message.seq - 1)
        }
        return (updatedSessions, messages.count)
    }

    /// Save the view context if there are changes
    func save() {
        let context = container.viewContext
        
        guard context.hasChanges else { return }
        
        do {
            try context.save()
            LogManager.shared.log("Context saved successfully", category: "Persistence")
        } catch {
            LogManager.shared.log("Failed to save context: \(error.localizedDescription)", category: "Persistence")
        }
    }

    /// Perform a background task. Sets the merge policy on the supplied
    /// context so uniqueness-constraint conflicts (e.g. CDMessage.id) merge
    /// instead of throwing — without this, default NSErrorMergePolicyType
    /// makes background saves fail and silently drop wire messages.
    func performBackgroundTask(_ block: @escaping (NSManagedObjectContext) -> Void) {
        container.performBackgroundTask { context in
            context.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
            block(context)
        }
    }
}

#if DEBUG
// MARK: - UI-test seeding (debug-only)

extension PersistenceController {
    /// Errors thrown by the debug-only UI-test seed when given invalid input.
    enum SeedError: LocalizedError {
        case nonPositiveMessageCount(Int)

        var errorDescription: String? {
            switch self {
            case .nonPositiveMessageCount(let count):
                return "seedLargeSession requires messageCount > 0, got \(count)"
            }
        }
    }

    /// Working directory the UI-test seed session lives under. AutoScrollCrashUITests
    /// navigates DirectoryListView → this directory → the session → ConversationView.
    static let uiTestSeedWorkingDirectory = "/uitest/AutoScrollCrash"

    /// Number of messages seeded — well above `CDMessage.maxMessagesPerSession`
    /// (the local window cap) so the conversation list is long enough to scroll
    /// through repeatedly and mirrors the large launch-time backlog from the
    /// crash report (count oscillated into the hundreds).
    static let uiTestSeedMessageCount = 300

    /// Seed a single large session into the view context for the autoscroll
    /// crash-guard UI test (`-uiTestSeedLargeSession`). Runs on the in-memory
    /// store built in `shared`, so it never touches on-disk data and starts
    /// clean on every launch. Debug-only; not compiled into release.
    func seedLargeSessionForUITesting() {
        let context = container.viewContext
        do {
            let sessionId = try Self.seedLargeSession(
                in: context,
                workingDirectory: Self.uiTestSeedWorkingDirectory,
                messageCount: Self.uiTestSeedMessageCount
            )
            try context.save()
            LogManager.shared.log(
                "🧪 Seeded large UI-test session \(sessionId.uuidString.lowercased()) with \(Self.uiTestSeedMessageCount) messages under \(Self.uiTestSeedWorkingDirectory)",
                category: "Persistence"
            )
        } catch {
            LogManager.shared.log(
                "🧪 Failed to seed large UI-test session: \(error.localizedDescription)",
                category: "Persistence"
            )
        }
    }

    /// Working directory and link of the LinkTapUITests seed session.
    static let uiTestLinkWorkingDirectory = "/uitest/Links"
    static let uiTestLinkURL = "https://example.com/untethered-link-test"

    /// Seed a two-message session whose reply contains `uiTestLinkURL`
    /// (`-uiTestSeedLinkSession`). Same isolated in-memory store as the large
    /// seed; debug-only.
    func seedLinkSessionForUITesting() {
        let context = container.viewContext
        let sessionId = UUID()
        let session = CDBackendSession(context: context)
        session.id = sessionId
        session.backendName = "UITest Link Session"
        session.workingDirectory = Self.uiTestLinkWorkingDirectory
        session.lastModified = Date()
        session.messageCount = 2
        session.preview = "Link seed"
        session.unreadCount = 0
        session.isLocallyCreated = false
        session.provider = "claude"

        let texts = [("user", "Where is the pull request?"),
                     ("assistant", "It is up at \(Self.uiTestLinkURL) for review.")]
        let base = Date().addingTimeInterval(-10)
        for (i, (role, text)) in texts.enumerated() {
            let message = CDMessage(context: context)
            message.id = UUID()
            message.sessionId = sessionId
            message.role = role
            message.text = text
            message.timestamp = base.addingTimeInterval(Double(i))
            message.offset = Int64(i)
            message.messageStatus = .confirmed
            message.session = session
        }
        do {
            try context.save()
            LogManager.shared.log("🧪 Seeded link UI-test session \(sessionId.uuidString.lowercased())", category: "Persistence")
        } catch {
            LogManager.shared.log("🧪 Failed to seed link UI-test session: \(error.localizedDescription)", category: "Persistence")
        }
    }

    /// Pure seed used by both the launch hook and unit tests. Creates one
    /// backend session under `workingDirectory` plus `messageCount` confirmed
    /// messages (alternating user/assistant) with strictly increasing
    /// timestamps and 0-based offsets, so `CDMessage.fetchMessages` returns them
    /// in stable chronological order. Does NOT save — the caller saves the
    /// context. Returns the new session id.
    @discardableResult
    static func seedLargeSession(
        in context: NSManagedObjectContext,
        workingDirectory: String,
        messageCount: Int
    ) throws -> UUID {
        // Reject degenerate input up front (also rules out the negative range
        // that would trap in the loop below). Validated before any object is
        // created, so a rejected call stages nothing.
        guard messageCount > 0 else {
            throw SeedError.nonPositiveMessageCount(messageCount)
        }

        let sessionId = UUID()

        let session = CDBackendSession(context: context)
        session.id = sessionId
        session.backendName = "UITest Large Session"
        session.workingDirectory = workingDirectory
        session.lastModified = Date()
        session.messageCount = Int32(messageCount)
        session.preview = "Seeded conversation for the autoscroll crash guard"
        session.unreadCount = 0
        // Backend-known (not locally created) so ConversationView treats it as a
        // real session; the subscribe it issues just no-ops without a backend.
        session.isLocallyCreated = false
        session.provider = "claude"

        // Anchor timestamps in the past so the whole backlog is "older" than now
        // and ordering is deterministic (1s apart, ascending).
        let base = Date().addingTimeInterval(-Double(messageCount))
        let filler = String(repeating: "lorem ipsum dolor sit amet ", count: 5)
        for i in 0..<messageCount {
            let message = CDMessage(context: context)
            message.id = UUID()
            message.sessionId = sessionId
            message.role = (i % 2 == 0) ? "user" : "assistant"
            message.text = "Seeded message \(i): \(filler)"
            message.timestamp = base.addingTimeInterval(Double(i))
            message.offset = Int64(i)
            message.messageStatus = .confirmed
            message.session = session
        }

        return sessionId
    }
}
#endif
