// MacTriageLoggingTests.swift
// The log lines that let someone reading only the shared log recognise each of the
// Mac app's known, unfixed problems (notes/mac-bug-hunt-2026-11-19.md, "Not fixed").
//
// Two kinds of test. The pure ones check the helpers that word a line or decide
// whether to write it. The others drive the silent path itself (a press dropped
// in a state, a message sent with no socket, a microphone opened with no owner)
// and assert that the line is in LogManager afterwards. None of them checks that
// a bug is fixed: the behaviour is unchanged, only reported.
//
// macOS only: the session machine, the BLE source and the menus are Mac code.

#if os(macOS)
import XCTest
import CoreBluetooth
import Speech
@testable import VoiceCode

private final class FakeBLECentralForTriage: BLECentral {
    var managerState: CBManagerState = .poweredOn
    weak var centralDelegate: BLECentralEvents?
    var connectedPeripheralIdentifier: UUID?
    func scanForButtonService() {}
    func stopScan() {}
    func resolveKnownPeripheral(_ id: UUID) {}
    func connectAdvertised() {}
    func connectKnown() {}
    func reconnectHeld() {}
    func cancelConnection() {}
    func subscribeToButtonEvents() {}
    func writeAppModeEnable(_ payload: Data) {}
}

final class MacTriageLoggingTests: XCTestCase {

    private let settingKeys = ["blueParrottEnabled", "headsetModeEnabled", "blueParrottPeripheralID",
                               "headsetAudibleCuesEnabled", "headsetAutoSend"]

    override func setUp() {
        super.setUp()
        settingKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        LogManager.shared.clearLogs()
    }

    override func tearDown() {
        settingKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        super.tearDown()
    }

    // MARK: - Helpers

    private func logs() -> String { LogManager.shared.getAllLogs() }

    private func drainMainQueue() {
        let e = expectation(description: "main-queue drain")
        DispatchQueue.main.async { e.fulfill() }
        wait(for: [e], timeout: 1.0)
    }

    private func assertLogged(_ needle: String, file: StaticString = #filePath, line: UInt = #line) {
        let all = logs()
        XCTAssertTrue(all.contains(needle), "expected the log to contain \"\(needle)\"; it holds:\n\(all)",
                      file: file, line: line)
    }

    private func assertNotLogged(_ needle: String, file: StaticString = #filePath, line: UInt = #line) {
        let all = logs()
        XCTAssertFalse(all.contains(needle), "the log must not contain \"\(needle)\"; it holds:\n\(all)",
                       file: file, line: line)
    }

    private struct Fixture {
        let manager: HeadsetRemoteCommandManager
        let input: MockVoiceInputForHeadset
        let output: MockVoiceOutputForHeadset
        let client: MockVoiceCodeClientForHeadset
        let settings: AppSettings
        let central: FakeBLECentralForTriage
    }

    /// A headset manager on mocked voice input, output and client. `engaged` turns
    /// the BlueParrott source on over a fake Bluetooth central, which is what lets
    /// headset and media-key presses through. No real Bluetooth, audio or socket.
    private func makeFixture(engaged: Bool = true) -> Fixture {
        let settings = AppSettings()
        let output = MockVoiceOutputForHeadset()
        let input = MockVoiceInputForHeadset(voiceOutputManager: output)
        input.stubBufferCount = 10
        let sync = SessionSyncManager(persistenceController: PersistenceController(inMemory: true),
                                      voiceOutputManager: output)
        let client = MockVoiceCodeClientForHeadset(serverURL: "ws://localhost:8080", voiceOutputManager: output,
                                                   sessionSyncManager: sync, appSettings: settings,
                                                   setupObservers: false)
        client.isConnected = true
        let central = FakeBLECentralForTriage()
        let sessionId = UUID()
        let manager = HeadsetRemoteCommandManager(
            voiceInput: input, voiceOutput: output, client: client, settings: settings,
            resolveActiveSession: { (sessionId, "/test/working-dir", false, "claude") })
        manager.makeBlueParrottBLEManager = {
            BlueParrottBLEManager(central: central, scheduleWork: { _, _ in }, savedIdentifier: { nil },
                                  persistIdentifier: { _ in }, clearSavedIdentifier: {})
        }
        manager.sessionScheduleWork = { _, _ in }
        manager.gestureScheduleAfter = { _, _ in }
        manager.earconPlayer = SpyEarconPlayer()
        if engaged {
            settings.blueParrottEnabled = true
            drainMainQueue()
        }
        return Fixture(manager: manager, input: input, output: output, client: client,
                       settings: settings, central: central)
    }

    /// Start a recording from the media key and let the microphone "open".
    private func startRecording(_ f: Fixture) {
        f.manager.simulateMediaTap()
        drainMainQueue()
        XCTAssertEqual(f.manager.testSessionState, .recording)
    }

    // MARK: - Pure: what an ignored event is worth saying

    func testIgnoredEventNote_namesAPressDroppedWhileThePromptIsBeingMade() {
        let note = SessionReducer.ignoredEventNote(.finalizing, .tap, source: .blueParrottBLE)
        XCTAssertEqual(note, "press dropped: tap from blueParrottBLE in state=finalizing (the recording is being turned into a prompt and presses are not queued)")
        XCTAssertNotNil(SessionReducer.ignoredEventNote(.finalizing, .holdStarted, source: .blueParrottBLE),
                        "a hold-to-talk in finalizing is dropped too")
        XCTAssertNotNil(SessionReducer.ignoredEventNote(.idle, .holdEnded, source: .blueParrottBLE))
    }

    func testIgnoredEventNote_namesSpeechTheMachineWillNotTrack() {
        for state in [SessionState.recording, .finalizing] {
            let note = SessionReducer.ignoredEventNote(state, .ttsStarted, source: .mediaKey)
            XCTAssertEqual(note?.contains("is NOT tracked"), true, "state \(state)")
        }
        // Speech already tracked, or a queued reply following another: nothing to say.
        XCTAssertNil(SessionReducer.ignoredEventNote(.speaking, .ttsStarted, source: .mediaKey))
    }

    func testIgnoredEventNote_staysQuietForRoutineIgnores() {
        // These fire many times an hour and mean nothing; logging them would push
        // the lines that matter out of the 5,000-line buffer.
        XCTAssertNil(SessionReducer.ignoredEventNote(.idle, .captureEnded, source: .ui))
        XCTAssertNil(SessionReducer.ignoredEventNote(.idle, .ttsEnded, source: .ui))
        XCTAssertNil(SessionReducer.ignoredEventNote(.idle, .backendUnavailable, source: .ui))
        XCTAssertNil(SessionReducer.ignoredEventNote(.finalizing, .captureEnded, source: .ui))
        XCTAssertNil(SessionReducer.ignoredEventNote(.awaitingResponse, .captureProducedAudio, source: .ui))
    }

    func testTheEventsTheNoteExistsForAreOnesTheReducerIgnores() {
        // The executor asks for a note only when reduce changed nothing. These are
        // the cases the note was written for; if the reducer starts acting on one,
        // the note for it is dead and this says so.
        for event in [SessionEvent.tap, .doubleTap, .holdStarted, .repeatRequested, .ttsStarted] {
            let (next, effects) = SessionReducer.reduce(.finalizing, event, source: .blueParrottBLE)
            XCTAssertEqual(next, .finalizing, "\(event)")
            XCTAssertTrue(effects.isEmpty, "\(event)")
        }
    }

    func testTranscriptionEventIsLoggedByLengthNotByContent() {
        XCTAssertEqual(SessionEvent.transcription("delete the production database").logName, "transcription(length=30)")
        XCTAssertEqual(SessionEvent.transcription(nil).logName, "transcription(length=0)")
        XCTAssertEqual(SessionEvent.tap.logName, "tap")
        let note = SessionReducer.ignoredEventNote(.idle, .transcription("delete the production database"), source: .ui)
        XCTAssertEqual(note?.contains("production"), false)
        XCTAssertEqual(note?.contains("length=30"), true)
    }

    func testStaleTranscriptIsTextFromACaptureWithNoAudio() {
        XCTAssertTrue(CaptureReadiness.isLikelyStaleTranscript(bufferCount: 0, textLength: 12))
        XCTAssertFalse(CaptureReadiness.isLikelyStaleTranscript(bufferCount: 0, textLength: 0))
        XCTAssertFalse(CaptureReadiness.isLikelyStaleTranscript(bufferCount: 3, textLength: 12))
    }

    // MARK: - Session machine: silent drops are reported

    /// "Presses while a prompt is being sent are dropped silently."
    func testAPressWhileThePromptIsBeingMadeIsLoggedAsDropped() {
        let f = makeFixture()
        startRecording(f)
        f.input.beginRecognitionForTesting()      // the final transcript is still on its way
        f.manager.simulateMediaTap()              // stop: recording → finalizing
        XCTAssertEqual(f.manager.testSessionState, .finalizing)

        f.manager.simulateMediaTap()              // the press under test

        XCTAssertEqual(f.manager.testSessionState, .finalizing, "behaviour is unchanged: the press does nothing")
        assertLogged("Session: press dropped: tap from mediaKey in state=finalizing")
        assertLogged("Session: recording → finalizing on tap (source=mediaKey)")
    }

    /// "Speech that starts while a prompt is being sent is never registered."
    func testSpeechStartingWhileThePromptIsBeingMadeIsLoggedAsUntracked() {
        let f = makeFixture()
        startRecording(f)
        f.input.beginRecognitionForTesting()
        f.manager.simulateMediaTap()
        XCTAssertEqual(f.manager.testSessionState, .finalizing)

        f.output.isSpeaking = true                // a held reply starts as the microphone closes
        drainMainQueue()

        XCTAssertEqual(f.manager.testSessionState, .finalizing, "behaviour is unchanged: speaking is not entered")
        assertLogged("Session: speech started in state=finalizing and is NOT tracked")

        // The next press is the symptom the user notices; it is flagged as well.
        f.manager.simulateMediaTap()
        assertLogged("this press arrived while speech is playing but state=finalizing, not speaking")
    }

    /// The microphone opened by something other than the session machine: the menu
    /// bar mic, Option+Space, or a start that ran after its own stop.
    func testMicrophoneOpenedWithNoRecordingOwnerIsLogged() {
        let f = makeFixture()
        XCTAssertEqual(f.manager.testSessionState, .idle)

        f.input.isRecording = true
        drainMainQueue()

        assertLogged("Session: microphone opened while state=idle: the session machine did not start this recording")
    }

    func testMicrophoneOpenedByTheSessionMachineIsNotFlagged() {
        let f = makeFixture()
        startRecording(f)
        assertNotLogged("microphone opened while state=")
    }

    /// "Turning BlueParrott off mid-recording leaves the microphone open."
    func testTurningBlueParrottOffMidRecordingIsLogged() {
        let f = makeFixture()
        startRecording(f)

        f.settings.blueParrottEnabled = false
        drainMainQueue()

        XCTAssertFalse(f.input.stopRecordingCalled, "behaviour is unchanged: nothing closes the microphone")
        assertLogged("Headset: BlueParrott turned off mid-recording (state=recording, micOpen=true")
    }

    /// "The keep-alive tone starts with headset control off and never stops."
    func testKeepAliveStartedWithHeadsetControlOffIsLogged() {
        let f = makeFixture(engaged: false)
        f.manager.toggleRecordingFromUI()         // on-screen mic: start
        drainMainQueue()
        f.manager.toggleRecordingFromUI()         // stop → resumeKeepAlive
        drainMainQueue()

        XCTAssertGreaterThanOrEqual(f.manager.keepAliveStartedCount, 1, "behaviour is unchanged: the tone starts")
        assertLogged("Headset: keep-alive started with headset control OFF (isActive=false, headsetModeEnabled=false")
        f.manager.stopKeepAlive()
    }

    /// "'Auto-send on recording stop' is ignored on the Mac."
    func testSendingWithAutoSendOffIsLoggedAsNotHonoured() {
        let f = makeFixture()
        f.settings.headsetAutoSend = false
        startRecording(f)
        f.input.transcribedText = "ship it"
        f.manager.simulateMediaTap()
        drainMainQueue()

        XCTAssertNotNil(f.client.lastSentMessage, "behaviour is unchanged: the prompt is sent anyway")
        assertLogged("'Auto-send on recording stop' is OFF (headsetAutoSend=false) but the Mac does not read it")
        assertLogged("Session: prompt length=7 handed to the active session directly sent=true")
        assertNotLogged("ship it")
    }

    func testSendingWithAutoSendOnSaysNothingAboutTheSetting() {
        let f = makeFixture()
        f.settings.headsetAutoSend = true
        startRecording(f)
        f.input.transcribedText = "ship it"
        f.manager.simulateMediaTap()
        drainMainQueue()
        assertNotLogged("Auto-send on recording stop")
    }

    /// "A press … can send stale text": text with no audio behind it is the
    /// previous recording's.
    func testTextFromACaptureWithNoAudioIsLoggedAsStale() {
        let f = makeFixture()
        startRecording(f)
        f.input.stubBufferCount = 0
        f.input.transcribedText = "the previous prompt"
        f.manager.simulateMediaTap()
        drainMainQueue()

        assertLogged("Session: transcript length=19 from a capture of 0 buffers")
        assertLogged("from a capture that delivered no audio: this is the PREVIOUS recording's text")
        assertNotLogged("the previous prompt")
    }

    // MARK: - Voice input

    /// "A late callback from the previous recognition can stop the new recording."
    func testTheEndOfAnOlderRecognitionArrivingDuringANewRecordingIsLogged() {
        let input = VoiceInputManager()
        let previous = input.beginRecognitionForTesting()
        let current = input.beginRecognitionForTesting()

        input.applyRecognitionUpdate(generation: previous, transcription: "old words", settles: true)

        XCTAssertEqual(input.transcribedText, "", "behaviour is unchanged: the stale text is not applied")
        assertLogged("VoiceInput: recognition #\(previous) ended after recording #\(current) had started, and its callback called stopRecording()")
        assertNotLogged("old words")
    }

    func testAStalePartialResultIsNotLogged() {
        let input = VoiceInputManager()
        let previous = input.beginRecognitionForTesting()
        _ = input.beginRecognitionForTesting()
        input.applyRecognitionUpdate(generation: previous, transcription: "old words", settles: false)
        assertNotLogged("ended after recording")
    }

    /// "A press of about 0.30 to 0.35 seconds during a reply can … leave the mic
    /// open": the stop arrives while the start is still waiting for speech to stop.
    func testAStopThatBeatsADeferredStartIsLogged() {
        let output = MockVoiceOutputForHeadset()
        let input = VoiceInputManager(voiceOutputManager: output)
        input.authorizationStatus = .denied           // the start stops short of any audio hardware
        input.startCaptureEngineOverride = { false }
        output.isSpeaking = true

        input.startRecording()                        // deferred until speech has stopped
        input.stopRecording()                         // the release, 30 ms later

        assertLogged("VoiceInput: stopRecording arrived while the start is still waiting for speech to stop")
        let opened = expectation(description: "the deferred start ran")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { opened.fulfill() }
        wait(for: [opened], timeout: 2.0)
        assertLogged("VoiceInput: opening the microphone for a recording that was already stopped")
    }

    func testAnOrdinaryStartAndStopDuringSpeechIsNotFlagged() {
        let output = MockVoiceOutputForHeadset()
        let input = VoiceInputManager(voiceOutputManager: output)
        input.authorizationStatus = .denied
        input.startCaptureEngineOverride = { false }
        output.isSpeaking = true

        input.startRecording()
        let started = expectation(description: "the deferred start ran")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { started.fulfill() }
        wait(for: [started], timeout: 2.0)
        input.stopRecording()

        assertNotLogged("still waiting for speech to stop")
        assertNotLogged("already stopped")
    }

    // MARK: - Connection

    private func makeRealClient(host: String) -> VoiceCodeClient {
        let output = MockVoiceOutputForHeadset()
        return VoiceCodeClient(
            serverURL: "ws://\(host):1",
            voiceOutputManager: output,
            sessionSyncManager: SessionSyncManager(persistenceController: PersistenceController(inMemory: true),
                                                   voiceOutputManager: output),
            appSettings: AppSettings(), setupObservers: false)
    }

    /// "A message sent with no socket is dropped silently and still removes the
    /// session from the priority queue."
    func testAPromptSentWithNoSocketIsLoggedAsDropped() {
        let client = makeRealClient(host: "triage-drop.invalid")
        let session = UUID().uuidString.lowercased()

        client.sendMessage(["type": "prompt", "text": "the words I said", "resume_session_id": session])

        assertLogged("DROPPED outgoing prompt resume=\(session.prefix(8))")
        assertLogged("It was a prompt for session \(session), which was still recorded as sent")
        assertNotLogged("the words I said")
    }

    func testAKeepalivePingWithNoSocketIsNotLogged() {
        let client = makeRealClient(host: "triage-ping.invalid")
        client.ping()
        assertNotLogged("DROPPED outgoing")
    }

    /// "'Connected' can stay showing with no socket": a hello handled after the
    /// socket has gone.
    func testHelloHandledWithNoSocketIsLogged() {
        let client = makeRealClient(host: "triage-hello.invalid")
        client.handleSocketFailure(errorDescription: "The network connection was lost.")
        XCTAssertFalse(client.isConnected)

        client.handleMessage(#"{"type":"hello","version":"\#(VoiceCodeClient.supportedProtocolVersion)"}"#)
        drainMainQueue()

        XCTAssertTrue(client.isConnected, "behaviour is unchanged: connected is raised with no socket")
        assertLogged("isConnected set to true with NO socket (a hello handled after its socket was gone; serverURL=ws://triage-hello.invalid:1")
        client.disconnect()
        drainMainQueue()
    }

    /// "A command started while already disconnected still hangs."
    func testACommandStartedWithNoSocketIsLogged() {
        let client = makeRealClient(host: "triage-command.invalid")
        let finished = expectation(description: "the caller was resumed by the disconnect")
        Task {
            let result = await client.executeCommand(commandId: "triage.build", workingDirectory: "/tmp/triage")
            XCTAssertNil(result)
            finished.fulfill()
        }
        let asked = expectation(description: "the command reached the main queue")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { asked.fulfill() }
        wait(for: [asked], timeout: 2.0)

        assertLogged("execute_command triage.build started with no socket")
        assertLogged("DROPPED outgoing execute_command")

        client.disconnect()                          // the only thing that resumes it
        wait(for: [finished], timeout: 2.0)
    }

    func testDroppedMessageNote() {
        let plain = VoiceCodeClient.droppedMessageNote(summary: "subscribe sess=abcd1234", promptTarget: nil, state: "socket=nil")
        XCTAssertTrue(plain.contains("DROPPED outgoing subscribe sess=abcd1234 — no socket (socket=nil)"))
        XCTAssertFalse(plain.contains("priority queue"))
        let prompt = VoiceCodeClient.droppedMessageNote(summary: "prompt len=4", promptTarget: "abc", state: "socket=nil")
        XCTAssertTrue(prompt.contains("prompt for session abc"))
        XCTAssertTrue(prompt.contains("removed from the priority queue"))
    }

    func testConnectedWithoutSocketNote() {
        XCTAssertNil(VoiceCodeClient.connectedWithoutSocketNote(hasSocket: true, cause: "x", serverURL: "ws://h:1",
                                                                reconnectTimerArmed: true, attempts: 0))
        let note = VoiceCodeClient.connectedWithoutSocketNote(hasSocket: false, cause: "a late hello",
                                                              serverURL: "ws://h:1", reconnectTimerArmed: true, attempts: 3)
        XCTAssertEqual(note?.contains("NO socket (a late hello; serverURL=ws://h:1, reconnect timer armed=true, attempts=3)"), true)
    }

    /// "A half-open connection is not detected": a missed pong is reported, without
    /// one line every thirty seconds for the length of the outage.
    func testMissedPongsAreLoggedThreeTimesThenEveryTenth() {
        let logged = (0...31).filter { VoiceCodeClient.shouldLogMissedPong(consecutive: $0) }
        XCTAssertEqual(logged, [1, 2, 3, 10, 20, 30])
    }

    // MARK: - Replies and speech

    /// "Two reply-ordering races … can skip speaking a reply": why a reply was not read.
    func testReplySpeechTallySaysWhyRepliesWereNotRead() {
        var tally = ReplySpeechTally()
        XCTAssertNil(tally.note(sessionId: "S", boundary: 0, boundaryName: "liveFromOffset", detail: "d"),
                     "no new assistant message, no line")
        tally.eligible = 1
        XCTAssertEqual(tally.note(sessionId: "ABC", boundary: 40, boundaryName: "liveFromOffset", detail: "next_offset=42"),
                       "🔈 session abc: 1 new assistant message(s), 1 to read; none held back (next_offset=42)")
        tally.belowBoundary = 2
        tally.boundaryNotSet = 3
        tally.alreadyAnnounced = 4
        XCTAssertEqual(tally.newAssistantMessages, 10)
        XCTAssertEqual(tally.note(sessionId: "abc", boundary: 40, boundaryName: "liveFromOffset", detail: "d"),
                       "🔈 session abc: 10 new assistant message(s), 1 to read; NOT read: 2 below liveFromOffset=40 (history), 3 because liveFromOffset is not set yet, 4 already announced (d)")
    }

    func testRepliesDroppedBecauseTheActiveSessionChangedAreNamed() {
        let session = UUID()
        let other = UUID()
        let note = ReplySpeechTally.droppedAtSpeakTimeNote(count: 2, sessionId: session, activeNow: other)
        XCTAssertTrue(note.contains("2 reply(ies) for session \(session.uuidString.lowercased()) NOT read"))
        XCTAssertTrue(note.contains("active=\(other.uuidString.lowercased())"))
        XCTAssertTrue(ReplySpeechTally.droppedAtSpeakTimeNote(count: 1, sessionId: session, activeNow: nil).contains("active=none"))
    }

    /// "A session change keeps queued replies that nothing then starts."
    func testQueueLeftWaitingNote() {
        XCTAssertNil(VoiceOutputManager.queueLeftWaitingNote(pendingCount: 0, hasCurrentUtterance: false, cause: "c"))
        XCTAssertNil(VoiceOutputManager.queueLeftWaitingNote(pendingCount: 2, hasCurrentUtterance: true, cause: "c"),
                     "a queue behind an utterance in flight is the normal case")
        XCTAssertEqual(VoiceOutputManager.queueLeftWaitingNote(pendingCount: 2, hasCurrentUtterance: false, cause: "a session change")?
                        .contains("2 queued reply(ies) left waiting with nothing being read after a session change"), true)
    }

    // MARK: - Settings and persistence

    /// "Pasted keys are not trimmed": the reason is logged, the key is not.
    func testRejectedAPIKeyIsDescribedWithoutItsContent() {
        let good = "untethered-" + String(repeating: "a1b2c3d4", count: 4)
        XCTAssertTrue(KeychainManager.shared.isValidAPIKeyFormat(good))

        let pasted = KeychainManager.describeRejectedAPIKey(good + "\n")
        XCTAssertTrue(pasted.contains("length=44 (want 43)"))
        XCTAssertTrue(pasted.contains("surrounding whitespace=true"))
        XCTAssertTrue(pasted.contains("valid once trimmed=true"))
        XCTAssertFalse(pasted.contains("a1b2c3d4"), "none of the key may reach the log")

        let oldPrefix = KeychainManager.describeRejectedAPIKey("voice-code-" + String(repeating: "a1b2c3d4", count: 4))
        XCTAssertTrue(oldPrefix.contains("prefix 'untethered-'=false"))
        XCTAssertTrue(oldPrefix.contains("old prefix 'voice-code-'=true"))
        XCTAssertFalse(oldPrefix.contains("a1b2c3d4"))
    }

    /// "Any error loading the store deletes the database … and leaves the -wal and
    /// -shm files behind": the files and their sizes are in the log.
    func testStoreFilesAreDescribedWithSizes() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("triage-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = folder.appendingPathComponent("VoiceCode.sqlite")
        try Data(count: 10).write(to: URL(fileURLWithPath: store.path + "-wal"))

        let described = PersistenceController.describeStoreFiles(store)

        XCTAssertTrue(described.contains("VoiceCode.sqlite=absent"))
        XCTAssertTrue(described.contains("VoiceCode.sqlite-wal=10 bytes"))
        XCTAssertTrue(described.contains("VoiceCode.sqlite-shm=absent"))
        XCTAssertEqual(PersistenceController.describeStoreFiles(nil), "store files: no store URL")
    }
}
#endif
