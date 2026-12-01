// VoiceInputManager.swift
// Speech-to-text using Apple Speech Framework

import Foundation
import Speech
import AVFoundation
#if os(macOS)
import CoreAudio
#endif

class VoiceInputManager: NSObject, ObservableObject {
    @Published var isRecording = false
    @Published var transcribedText = ""
    @Published var authorizationStatus: SFSpeechRecognizerAuthorizationStatus = .notDetermined

    private var audioEngine: AVAudioEngine?
    private var speechRecognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?

    /// Per-buffer capture diagnostics for the current recording, fed one sample per
    /// audio buffer from the engine tap. Two jobs: (1) snapshotted and logged on stop
    /// as the `capture summary firstAudio=…` line; (2) exposes a LIVE buffer count
    /// (`capturedBufferCount`) so the session executor's `captureGrace` timer can tell
    /// a dead input route (zero buffers) from a live one, and fires
    /// `onCaptureProducedAudio` the instant the first non-silent buffer arrives. These
    /// are the capture-readiness signals the headset session machine consumes (F3,
    /// `captureProducedAudio` / `captureStalled`). Internal (not private) so the live
    /// signals can be exercised in tests by seeding a monitor directly.
    var captureMonitor: AudioCaptureMonitor?

    /// Fired (on the main queue, at most once per capture) when the tap delivers its
    /// first non-silent buffer — the input route is live and producing audio. The
    /// session executor wires this to feed the reducer's `captureProducedAudio` event
    /// (F3 readiness), which cancels the capture-grace watchdog. The restart/grace
    /// DECISION lives in the session reducer, not here; this manager only emits the
    /// raw signal.
    var onCaptureProducedAudio: (() -> Void)?

    /// Live count of audio buffers the tap has delivered for the current capture (0
    /// when no capture is active). The session executor's `captureGrace` timer reads
    /// this: still zero when the grace window elapses ⇒ a dead route ⇒ it feeds the
    /// reducer's `captureStalled` event (→ `restartCapture`). A silent-but-present
    /// buffer still counts — that is the F2 warm-up dead zone (a live route), not the
    /// F3 zero-buffer dead route.
    var capturedBufferCount: Int { captureMonitor?.bufferCount ?? 0 }

    /// Reference to voice output manager for muting TTS during recording
    private weak var voiceOutputManager: VoiceOutputManager?

    /// True while THIS instance holds the recording-active gate raised on the
    /// shared VoiceOutputManager. Multiple VoiceInputManagers share one
    /// VoiceOutputManager (one per ConversationView, plus the macOS menu-bar
    /// instance), so deinit must release ONLY the gate this instance owns —
    /// clearing unconditionally would let a non-recording manager's deallocation
    /// wipe the gate another manager raised while actively recording, re-opening
    /// the TTS-into-open-mic feedback loop. Tracked in lockstep with
    /// `voiceOutputManager.isRecordingActive`. Internal (not private) so the
    /// ownership invariant can be exercised in tests, mirroring `isRecordingActive`.
    var didRaiseRecordingGate = false

    var onTranscriptionComplete: ((String) -> Void)?

    /// Fired on the main queue when `startRecording` gives up for a reason a retry cannot
    /// fix (speech recognition not authorized), with `transcribedText` already cleared. The
    /// headset session uses it to leave `.recording` at once instead of waiting out the
    /// capture-grace retries on an engine that never started.
    var onCaptureStartFailed: ((String) -> Void)?

    /// How long `awaitFinalTranscription` waits for the recognizer's final result, after
    /// the audio ends, before it settles for the text it already has.
    static let finalTranscriptionTimeout: TimeInterval = 2.0

    /// Bumped for each recognition task so a late callback from an earlier task can't
    /// change the current recording's text or settle its waiters.
    private var recognitionGeneration = 0
    /// False from the moment a recognition task starts until its final result (or error)
    /// has been applied to `transcribedText`. True when nothing is in flight.
    private(set) var recognitionSettled = true
    private var transcriptWaiters: [(String) -> Void] = []

    /// True while `startRecording` is waiting for speech to stop before it opens the
    /// microphone. A stop that arrives in that window cannot cancel the start: the
    /// microphone still opens afterwards, with nobody left to close it. Kept only so
    /// the log can say that this happened.
    private var startWaitingForSpeechToStop = false
    private var stopArrivedWhileStartWaiting = false
    private var configurationObserver: NSObjectProtocol?

    // MARK: Second recognizer (see FinalTranscriber)

    /// Re-reads each finished recording; its text replaces Apple's when it has one. Set on the
    /// Mac to the on-device model; nil means Apple's text is sent as it always was.
    var finalTranscriber: FinalTranscriber?
    /// Terms learned from the sessions, given to both recognizers.
    var vocabularyProvider: () -> [String] = { SpeechVocabularyStore.shared.terms }
    /// Extra time `awaitFinalTranscription` allows while the second recognizer is working.
    static let finalTranscriberAllowance: TimeInterval = 3.0
    /// Audio of the current recording, kept for the second recognizer.
    private var sampleCollector: AudioSampleCollector?
    /// The second recognizer's work on one recording.
    private struct FinalTranscriberJob {
        let generation: Int
        /// Apple's recognizer has finished; settle as soon as this job does.
        var settleWhenDone = false
        /// Done, with or without text.
        var finished = false
        /// Its text, once it had one. Apple's later results no longer replace it.
        var text: String?
    }
    private var finalTranscriberJob: FinalTranscriberJob?

    #if os(iOS)
    /// When this returns true, the recording audio session adds `.allowBluetoothHFP`
    /// (the HFP/SCO profile), engaging a Bluetooth headset's mic for input instead
    /// of the phone's built-in mic. Default false keeps AirPods and other AVRCP
    /// headsets in A2DP so MPRemoteCommandCenter keeps delivering stem presses.
    /// `HeadsetRemoteCommandManager` sets this to follow BlueParrott connection —
    /// the BlueParrott's buttons arrive over BLE, not AVRCP, so HFP costs us no
    /// button delivery and is the only way to capture from its mic. See
    /// `recordingCategoryOptions(prefersBluetoothHFP:)`.
    var prefersBluetoothHFPInput: () -> Bool = { false }

    /// Pure decision for the `.playAndRecord` capture category options, factored out
    /// for unit testing without touching the real `AVAudioSession`.
    ///
    /// `.allowBluetoothA2DP` is always present: without it `.playAndRecord` routes
    /// output to the earpiece [Receiver] rather than a Bluetooth headset, and the
    /// silence keep-alive player must reach the headset via A2DP to hold the Now
    /// Playing slot. It does NOT activate HFP — the headset stays in A2DP.
    ///
    /// `.allowBluetoothHFP` (HFP/SCO) is added only when `prefersBluetoothHFP` is true.
    /// It is what actually routes the *input* through the headset mic, but it also
    /// forces AirPods into HFP (16 kHz narrowband output) and breaks AVRCP stem-press
    /// delivery — so it is opt-in, enabled for the BlueParrott (BLE buttons) only.
    ///
    /// `.mixWithOthers` is deliberately never set: it disqualifies us from being the
    /// Now Playing app, so iOS stops delivering AVRCP commands to our handlers.
    static func recordingCategoryOptions(prefersBluetoothHFP: Bool) -> AVAudioSession.CategoryOptions {
        var options: AVAudioSession.CategoryOptions = [.allowBluetoothA2DP]
        if prefersBluetoothHFP {
            options.insert(.allowBluetoothHFP)
        }
        return options
    }
    #endif

    init(voiceOutputManager: VoiceOutputManager? = nil) {
        self.voiceOutputManager = voiceOutputManager
        super.init()
        speechRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
        authorizationStatus = SFSpeechRecognizer.authorizationStatus()
        #if os(macOS) && canImport(FluidAudio)
        finalTranscriber = OnDeviceSpeechRecognizer.shared
        #endif
    }

    private func log(_ message: String) {
        LogManager.shared.log(message, category: "VoiceInput")
    }

    // MARK: - Authorization

    func requestAuthorization(completion: @escaping (Bool) -> Void) {
        // Skip permission prompts during UI tests to prevent blocking automation
        if TestingEnvironment.isUITesting {
            completion(false)
            return
        }

        SFSpeechRecognizer.requestAuthorization { status in
            DispatchQueue.main.async {
                self.authorizationStatus = status
                completion(status == .authorized)
            }
        }
    }

    // MARK: - Recording

    /// Start recording.
    ///
    /// `onSessionReady` is called (on the main queue) immediately after the iOS
    /// audio session has been switched to `.playAndRecord` — before the audio
    /// engine starts. This lets the caller (e.g. `HeadsetRemoteCommandManager`)
    /// restart any audio-output keep-alive player in the correct session context,
    /// so it doesn't lose the Now Playing slot mid-recording.
    /// Test seam: stands in for starting the audio engine, so a capture that cannot
    /// start (no usable input device) can be driven without audio hardware.
    var startCaptureEngineOverride: (() -> Bool)?

    /// What building a capture engine produced. `engine` and `monitor` are kept even when the
    /// engine failed to start, so a later `restartCapture()` can still tell a capture was tried.
    struct CaptureBuild {
        var engine: AVAudioEngine?
        var monitor: AudioCaptureMonitor?
        var started: Bool
    }

    #if os(macOS)
    // MARK: Opening the microphone without freezing the app
    //
    // `AVAudioEngine.inputNode` asks the audio daemon about the input device and waits for
    // the answer. Just after a Bluetooth headset changes mode the daemon can leave it waiting
    // for half a minute, once for five minutes, and on the main thread that is a frozen app.
    // So on the Mac the engine is built on a queue of its own while the main thread carries
    // on, with a deadline: past it the recording is given up (the headset session returns to
    // idle with the error cue, and the next tap tries again) and whatever the build finally
    // produces is closed and thrown away.

    /// How long the microphone gets to open before the recording is given up.
    var captureStartTimeout: TimeInterval = 3.0

    /// Test seam: stands in for building the engine, which runs off the main thread.
    var buildCaptureEngineOverride: (() -> CaptureBuild)?

    private let captureBuildQueue = DispatchQueue(label: "dev.910labs.VoiceInput.captureBuild", qos: .userInitiated)
    private let captureStartLock = NSLock()
    private var captureStartCounter = 0
    private var liveCaptureStart: Int?
    #endif

    func startRecording(onSessionReady: (() -> Void)? = nil) {
        log("VoiceInput: startRecording")
        // Gate up FIRST — blocks any new speech (e.g. WebSocket-delivered
        // assistant messages auto-spoken by SessionSyncManager) from being
        // enqueued during the async window between here and audio session
        // configuration. Cleared in stopRecording() or on any error exit below.
        voiceOutputManager?.isRecordingActive = true
        didRaiseRecordingGate = true

        // Stop TTS first so the mic doesn't pick up speech output AND so the
        // synthesizer fully releases the audio session before we flip it to
        // .record. Without waiting, the first tap of the mic during TTS would
        // configure the session while AVSpeechSynthesizer was still tearing
        // down, and the audio engine would start without producing audio
        // buffers — the user had to tap stop and tap mic again to recover.
        if let voiceOutputManager = voiceOutputManager, voiceOutputManager.isSpeaking {
            startWaitingForSpeechToStop = true
            let asked = CFAbsoluteTimeGetCurrent()
            voiceOutputManager.stop { [weak self] in
                guard let self = self else { return }
                self.startWaitingForSpeechToStop = false
                if self.stopArrivedWhileStartWaiting {
                    self.stopArrivedWhileStartWaiting = false
                    let waited = Int((CFAbsoluteTimeGetCurrent() - asked) * 1000)
                    self.log("⚠️ VoiceInput: opening the microphone for a recording that was already stopped (the start waited \(waited)ms for speech to stop and the stop came first): nothing will close it, and the stop read the previous transcript (length=\(self.transcribedText.count))")
                }
                self.startRecordingAfterTTSStopped(onSessionReady: onSessionReady)
            }
        } else {
            voiceOutputManager?.stop()
            startRecordingAfterTTSStopped(onSessionReady: onSessionReady)
        }
    }

    private func startRecordingAfterTTSStopped(onSessionReady: (() -> Void)? = nil) {
        // Clear the recording-active gate on any early/error return below; only
        // the successful path keeps it raised. A single defer covers every
        // current and future error path automatically — no per-exit cleanup to
        // forget (a stuck-true flag would suppress all TTS until app relaunch).
        var recordingStarted = false
        defer {
            if !recordingStarted {
                voiceOutputManager?.isRecordingActive = false
                didRaiseRecordingGate = false
            }
        }

        // Check authorization
        guard authorizationStatus == .authorized else {
            let status = Self.describe(authorizationStatus)
            log("Speech recognition not authorized (status=\(status))")
            reportCaptureStartFailed("speech recognition not authorized (status=\(status))")
            return
        }

        // Cancel any ongoing recognition
        if recognitionTask != nil {
            recognitionTask?.cancel()
            recognitionTask = nil
            // Nobody will hear from the cancelled task; release anyone still waiting on it.
            settleRecognition()
        }

        #if os(iOS)
        // iOS requires explicit audio session configuration.
        // .playAndRecord keeps the app in the Now Playing slot so MPRemoteCommandCenter
        // continues delivering AirPod/headset button events during recording.
        // .record alone loses playback capability and causes the second button press
        // to be routed to another app instead of ours.
        let audioSession = AVAudioSession.sharedInstance()
        let prevCategory = audioSession.category.rawValue
        let prevMode = audioSession.mode.rawValue
        do {
            // Options decided by recordingCategoryOptions(prefersBluetoothHFP:):
            // always .allowBluetoothA2DP (output to the headset + Now Playing slot),
            // plus .allowBluetooth (HFP mic) only when a BlueParrott is connected.
            // Without HFP, .playAndRecord captures from the phone's built-in mic
            // even while a Bluetooth headset is worn — the "mic across the car" bug.
            let options = Self.recordingCategoryOptions(prefersBluetoothHFP: prefersBluetoothHFPInput())
            try audioSession.setCategory(.playAndRecord, mode: .default, options: options)
            try audioSession.setActive(true)
            log("VoiceInput: audio session → .playAndRecord/.default opts=\(options.rawValue) (was \(prevCategory)/\(prevMode)) route=\(audioSession.currentRoute.inputs.map(\.portName))")
            // Notify caller that session is in .playAndRecord context. Dispatched
            // async on main so it runs after this function returns and after
            // audioEngine.start() — but still in the .playAndRecord session.
            // HeadsetRemoteCommandManager uses this to reconstruct the silence player
            // in the new session context so it actually starts outputting audio.
            DispatchQueue.main.async { onSessionReady?() }
        } catch {
            log("❌ VoiceInput: failed to configure audio session: \(error.localizedDescription) (was \(prevCategory)/\(prevMode))")
            return
        }
        #endif
        // macOS: AVAudioEngine handles audio routing automatically

        // Create recognition request
        recognitionRequest = SFSpeechAudioBufferRecognitionRequest()
        guard let recognitionRequest = recognitionRequest else {
            log("Unable to create recognition request")
            return
        }

        recognitionRequest.shouldReportPartialResults = true
        // The learned vocabulary, so Apple's recognizer expects the project and tool names.
        let vocabulary = vocabularyProvider()
        recognitionRequest.contextualStrings = Array(vocabulary.prefix(SpeechVocabularyStore.maxAppleTerms))
        // Keep the audio for the second recognizer when it is selected and loaded.
        sampleCollector = finalTranscriber?.isReadyToTranscribe == true ? AudioSampleCollector() : nil
        log("VoiceInput: recognizing with \(min(vocabulary.count, SpeechVocabularyStore.maxAppleTerms)) learned terms\(sampleCollector != nil ? ", on-device model re-reads the recording" : "")")

        #if os(macOS)
        if startCaptureEngineOverride == nil {
            // The engine is built in the background (see beginCaptureStart). The recording
            // gate stays raised meanwhile; beginCaptureStart's outcome lowers it on failure.
            recordingStarted = true
            beginCaptureStart(recognitionRequest: recognitionRequest)
            return
        }
        #endif

        // Build the engine + diagnostic tap + capture monitor and start the input
        // route. Shared with restartCapture() so the F3 recovery path stands up an
        // identical capture.
        guard startCaptureEngineOverride?() ?? startCaptureEngine() else {
            // Nothing was recorded. The previous recording's text is still in
            // `transcribedText` (on the Mac nothing clears it after a send) and the
            // recognizer counts as settled, so whoever finalizes this failed attempt
            // was handed the previous prompt, and sent it to the agent a second time.
            DispatchQueue.main.async { [weak self] in self?.transcribedText = "" }
            return
        }
        recordingStarted = true
        finishStartingRecording(recognitionRequest: recognitionRequest)
    }

    /// The rest of starting a recording once the capture engine is running: start the
    /// recognition task, then publish that recording is under way.
    private func finishStartingRecording(recognitionRequest: SFSpeechAudioBufferRecognitionRequest) {
        // Start recognition task
        recognitionGeneration += 1
        let generation = recognitionGeneration
        recognitionSettled = false
        finalTranscriberJob = nil
        recognitionTask = speechRecognizer?.recognitionTask(with: recognitionRequest) { [weak self] result, error in
            guard let self = self else { return }

            // Apply the text first, then settle: anyone waiting in awaitFinalTranscription
            // gets the final transcript, not the partial one that was current at stop time.
            let transcription = result?.bestTranscription.formattedString
            let settles = error != nil || result?.isFinal == true
            DispatchQueue.main.async {
                self.applyRecognitionUpdate(generation: generation, transcription: transcription, settles: settles)
            }

            if let error = error {
                self.log("VoiceInput: recognition ended with error: \(error.localizedDescription), isFinal=\(result?.isFinal ?? false)")
                self.stopRecording()
            } else if result?.isFinal == true {
                self.log("VoiceInput: recognition finalized, text='\(result?.bestTranscription.formattedString ?? "")'")
                self.stopRecording()
            }
        }

        // No recognizer means no task and no callback to wait for.
        if recognitionTask == nil { recognitionSettled = true }

        log("VoiceInput: recording started — engine running")
        DispatchQueue.main.async {
            self.isRecording = true
            // Keep the gate consistent with isRecording: if stopRecording() ran
            // during the async stop-completion window and cleared the flag,
            // re-raise it so TTS stays suppressed while the mic is actually open.
            self.voiceOutputManager?.isRecordingActive = true
            self.didRaiseRecordingGate = true
            self.transcribedText = ""
        }
    }

    // MARK: - Final transcript

    /// Apply a recognizer callback to the current recording. Runs on the main queue.
    /// Ignored when `generation` is not the current task's. Internal so tests can drive
    /// the recognizer's results without a live audio route.
    func applyRecognitionUpdate(generation: Int, transcription: String?, settles: Bool) {
        guard generation == recognitionGeneration else {
            // A partial result from an older task is dropped and matters to nobody.
            // Its END is different: the recognizer callback that delivered it has
            // also called stopRecording(), which does not check whose recording is
            // running.
            if settles {
                log("⚠️ VoiceInput: recognition #\(generation) ended after recording #\(recognitionGeneration) had started, and its callback called stopRecording(): the current recording was stopped by the previous one (isRecording=\(isRecording), buffers so far=\(capturedBufferCount))")
            }
            return
        }
        // Once the second recognizer has its text, Apple's later results don't replace it.
        let secondRecognizerSpoke = finalTranscriberJob?.generation == generation && finalTranscriberJob?.text != nil
        if let transcription, !secondRecognizerSpoke { transcribedText = transcription }
        guard settles else { return }
        if var job = finalTranscriberJob, job.generation == generation, !job.finished {
            // Wait for the second recognizer before handing the transcript out.
            job.settleWhenDone = true
            finalTranscriberJob = job
            return
        }
        settleRecognition()
    }

    /// Start the second recognizer on the recording that just stopped. Main queue; does
    /// nothing when it is not in use or already started for this recording.
    private func startFinalTranscriberIfNeeded() {
        guard let collector = sampleCollector else { return }
        sampleCollector = nil
        guard let transcriber = finalTranscriber, let audio = collector.drain() else { return }
        let generation = recognitionGeneration
        finalTranscriberJob = FinalTranscriberJob(generation: generation)
        let vocabulary = vocabularyProvider()
        Task.detached(priority: .userInitiated) { [weak self] in
            let result = await transcriber.transcribe(samples: audio.samples, sampleRate: audio.sampleRate,
                                                      vocabulary: vocabulary)
            DispatchQueue.main.async {
                self?.finishFinalTranscriber(generation: generation, result: result,
                                             audioSeconds: Double(audio.samples.count) / audio.sampleRate)
            }
        }
    }

    /// The second recognizer finished. Main queue. Internal so tests can drive it.
    func finishFinalTranscriber(generation: Int, result: FinalTranscript?, audioSeconds: Double) {
        guard var job = finalTranscriberJob, job.generation == generation, generation == recognitionGeneration else {
            log("VoiceInput: on-device transcript for recording #\(generation) arrived after recording #\(recognitionGeneration) began — dropped")
            return
        }
        let appleText = transcribedText
        job.finished = true
        if let result, !result.text.isEmpty {
            job.text = result.text
            transcribedText = result.text
            let boosted = result.boostedTerms.isEmpty ? "" : ", boosted: \(result.boostedTerms.joined(separator: ", "))"
            log("🎙️ VoiceInput: on-device model read \(String(format: "%.1f", audioSeconds))s in \(String(format: "%.2f", result.seconds))s\(boosted)\n  Apple:     '\(appleText)'\n  on-device: '\(result.text)'")
        } else {
            log("VoiceInput: on-device model had no text for \(String(format: "%.1f", audioSeconds))s of audio — sending Apple's ('\(appleText)')")
        }
        finalTranscriberJob = job
        if job.settleWhenDone { settleRecognition() }
    }

    /// Test seam: hand the second recognizer a recording's audio as if the tap had captured it.
    func seedFinalTranscriberAudioForTesting(samples: [Float], sampleRate: Double) {
        let collector = AudioSampleCollector()
        samples.withUnsafeBufferPointer { buffer in
            if let base = buffer.baseAddress { collector.append(base, count: buffer.count, sampleRate: sampleRate) }
        }
        sampleCollector = collector
    }

    private func settleRecognition() {
        recognitionSettled = true
        let waiters = transcriptWaiters
        transcriptWaiters = []
        for waiter in waiters { waiter(transcribedText) }
    }

    /// Mark a recognition task as in flight and return its generation. Test seam for
    /// `applyRecognitionUpdate`; the real task start does the same inline.
    @discardableResult
    func beginRecognitionForTesting() -> Int {
        recognitionGeneration += 1
        recognitionSettled = false
        return recognitionGeneration
    }

    /// Hand `completion` the transcript once the recognizer has delivered its final result
    /// for the recording that just stopped, on the main queue, exactly once.
    ///
    /// Call after `stopRecording()`. Stopping ends the audio, but the recognizer's final
    /// result — which can carry words the partial results did not yet have — arrives a
    /// little later. Reading `transcribedText` straight after the stop drops the end of
    /// the sentence. If nothing is in flight this completes on the next main-queue hop; if
    /// the final result never comes it completes after `timeout` with the text so far, so
    /// a caller waiting on it can never be stranded.
    func awaitFinalTranscription(timeout: TimeInterval = VoiceInputManager.finalTranscriptionTimeout,
                                 completion: @escaping (String) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if self.recognitionSettled {
                completion(self.transcribedText)
                return
            }
            var done = false
            let finish: (String) -> Void = { text in
                guard !done else { return }
                done = true
                completion(text)
            }
            self.transcriptWaiters.append(finish)
            // The second recognizer runs after the audio ends; give it time before settling for Apple's text.
            let pendingJob = self.finalTranscriberJob.map { !$0.finished } ?? false
            let timeout = timeout + (pendingJob || self.sampleCollector != nil ? Self.finalTranscriberAllowance : 0)
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard let self = self, !done else { return }
                self.log("VoiceInput: no final transcript within \(timeout)s — using the text so far (length=\(self.transcribedText.count))")
                finish(self.transcribedText)
            }
        }
    }

    /// Tell the owner that recording could not start for a reason a retry cannot fix.
    /// Clears the previous recording's text first so the failed attempt can't resend it.
    private func reportCaptureStartFailed(_ reason: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.transcribedText = ""
            self.onCaptureStartFailed?(reason)
        }
    }

    // MARK: - Capture engine

    /// Build a fresh `AVAudioEngine`, install the diagnostic tap, and start the input
    /// route, appending captured buffers to the current `recognitionRequest`. Shared by
    /// the initial start (`startRecordingAfterTTSStopped`) and the F3 restart
    /// (`restartCapture`). Returns false if there is no recognition request or the
    /// engine fails to start. (Re)creates the per-buffer capture monitor — the source of
    /// the live readiness signals (`capturedBufferCount`, `onCaptureProducedAudio`) and
    /// the `capture summary` line — and logs the input device + format so an HFP warm-up
    /// dead zone (silent buffers) can be told apart from a dead route (no buffers).
    @discardableResult
    private func startCaptureEngine() -> Bool {
        guard let recognitionRequest = recognitionRequest else {
            log("VoiceInput: cannot start capture — no recognition request")
            return false
        }
        let build = buildCaptureEngine(recognitionRequest: recognitionRequest, collector: sampleCollector)
        audioEngine = build.engine
        captureMonitor = build.monitor
        if let engine = build.engine { observeConfigurationChanges(of: engine) }
        return build.started
    }

    /// Create, tap and start the engine. Touches no state of this object, so it can run off
    /// the main thread: it can block on the audio hardware (see "Opening the microphone
    /// without freezing the app").
    private func buildCaptureEngine(recognitionRequest: SFSpeechAudioBufferRecognitionRequest,
                                    collector: AudioSampleCollector?) -> CaptureBuild {
        // Each step below can block on the audio hardware, especially just after a Bluetooth
        // route change. A freeze's log ends at the last of these it reached.
        log("VoiceInput: creating the audio engine")
        let engine = AVAudioEngine()
        log("VoiceInput: audio engine created — opening the input node")
        let inputNode = engine.inputNode
        log("VoiceInput: input node open — reading its format")
        let recordingFormat = inputNode.outputFormat(forBus: 0)

        log("VoiceInput: input device=\(currentInputDescription()) format=\(Int(recordingFormat.sampleRate))Hz/\(recordingFormat.channelCount)ch")
        // An input route that is missing or mid-switch (a Bluetooth headset moving
        // between A2DP and HFP, a device unplugged) reports 0 Hz or 0 channels.
        // installTap raises an Objective-C exception for that format, which Swift
        // cannot catch: the app dies. Refuse it here instead. The caller treats a
        // false return as a capture that did not start, and the headset session's
        // capture-grace timer retries a cold route.
        guard Self.isUsableCaptureFormat(sampleRate: recordingFormat.sampleRate,
                                         channelCount: recordingFormat.channelCount) else {
            log("❌ VoiceInput: input format is not usable (\(recordingFormat.sampleRate)Hz/\(recordingFormat.channelCount)ch) — not starting capture")
            return CaptureBuild(engine: nil, monitor: nil, started: false)
        }
        let monitor = AudioCaptureMonitor(startTime: CFAbsoluteTimeGetCurrent()) { [weak self] in
            self?.handleCaptureProducedAudio()
        }

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: recordingFormat) { buffer, _ in
            monitor.record(peak: VoiceInputManager.peakAmplitude(of: buffer),
                           frames: Int(buffer.frameLength),
                           at: CFAbsoluteTimeGetCurrent())
            recognitionRequest.append(buffer)
            if let collector, let channel = buffer.floatChannelData?[0] {
                collector.append(channel, count: Int(buffer.frameLength), sampleRate: buffer.format.sampleRate)
            }
        }

        engine.prepare()
        do {
            try engine.start()
            return CaptureBuild(engine: engine, monitor: monitor, started: true)
        } catch {
            log("Failed to start audio engine: \(error)")
            return CaptureBuild(engine: engine, monitor: monitor, started: false)
        }
    }

    #if os(macOS)
    /// Build the capture engine on `captureBuildQueue` and carry on from the main thread when
    /// it is ready — or give the recording up if it is not ready in `captureStartTimeout`.
    /// Called on the main thread with the recording gate raised.
    private func beginCaptureStart(recognitionRequest: SFSpeechAudioBufferRecognitionRequest) {
        let attempt = registerCaptureStart()
        let timeout = captureStartTimeout
        // Read on the main thread; the build runs on its own queue.
        let collector = sampleCollector
        captureBuildQueue.async { [weak self] in
            guard let self = self else { return }
            // An attempt already given up (an earlier build was stuck, then this tap timed
            // out while queued behind it) is not worth building.
            guard self.isLiveCaptureStart(attempt) else {
                self.log("VoiceInput: skipping a microphone start that was already given up")
                return
            }
            let build = self.buildCaptureEngineOverride?()
                ?? self.buildCaptureEngine(recognitionRequest: recognitionRequest, collector: collector)
            DispatchQueue.main.async {
                self.captureBuilt(build, attempt: attempt, recognitionRequest: recognitionRequest)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
            self?.captureStartTimedOut(attempt: attempt, after: timeout)
        }
    }

    /// Main thread. The build finished: use it if its attempt is still wanted, else close it.
    private func captureBuilt(_ build: CaptureBuild, attempt: Int,
                              recognitionRequest: SFSpeechAudioBufferRecognitionRequest) {
        guard concludeCaptureStart(attempt) else {
            log("VoiceInput: the microphone opened after its recording was given up — closing it")
            discardLate(build)
            return
        }
        audioEngine = build.engine
        captureMonitor = build.monitor
        // Registered here, on the main thread, not in the build: the build runs off it.
        if let engine = build.engine { observeConfigurationChanges(of: engine) }
        guard build.started else {
            // Same as a synchronous start that returned false: nothing was recorded, and the
            // previous text must not be handed to whoever finalizes this attempt.
            transcribedText = ""
            voiceOutputManager?.isRecordingActive = false
            didRaiseRecordingGate = false
            return
        }
        finishStartingRecording(recognitionRequest: recognitionRequest)
    }

    /// Main thread. The deadline passed: if the build is still outstanding, give the recording up.
    private func captureStartTimedOut(attempt: Int, after timeout: TimeInterval) {
        guard concludeCaptureStart(attempt) else { return }
        log("❌ VoiceInput: the microphone did not open within \(timeout)s — giving this recording up (the audio system is slow to answer, often just after a Bluetooth headset changes mode)")
        voiceOutputManager?.isRecordingActive = false
        didRaiseRecordingGate = false
        reportCaptureStartFailed("the audio system is not answering")
    }

    /// Stop whatever the late build made, off the main thread: closing it can block like
    /// opening it did.
    private func discardLate(_ build: CaptureBuild) {
        guard let engine = build.engine else { return }
        captureBuildQueue.async {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
        }
    }

    /// Abandon a start still waiting for its build (the recording was stopped meanwhile).
    /// Safe from any thread.
    private func cancelPendingCaptureStart() {
        captureStartLock.lock()
        liveCaptureStart = nil
        captureStartLock.unlock()
    }

    private func registerCaptureStart() -> Int {
        captureStartLock.lock()
        defer { captureStartLock.unlock() }
        captureStartCounter += 1
        liveCaptureStart = captureStartCounter
        return captureStartCounter
    }

    private func isLiveCaptureStart(_ attempt: Int) -> Bool {
        captureStartLock.lock()
        defer { captureStartLock.unlock() }
        return liveCaptureStart == attempt
    }

    /// Whether `attempt` was still wanted; ends it either way, so exactly one of the build's
    /// completion and the deadline acts on it.
    private func concludeCaptureStart(_ attempt: Int) -> Bool {
        captureStartLock.lock()
        defer { captureStartLock.unlock() }
        guard liveCaptureStart == attempt else { return false }
        liveCaptureStart = nil
        return true
    }
    #endif

    /// F3 recovery entry point: tear down the (dead) capture engine and stand up a
    /// fresh one mid-recording WITHOUT touching session state — `isRecording`, the
    /// recording gate, and the in-flight `recognitionRequest`/`recognitionTask` are all
    /// left intact, so the restarted input route feeds the same recognition. The
    /// DECISION to call this (a `captureGrace` window that elapsed with zero buffers)
    /// lives in the session executor/reducer; this is just the mechanism.
    ///
    /// Idempotent and order-independent with `stopRecording()`: a no-op when no capture
    /// is active, and the fresh engine it builds is torn down by a later
    /// `stopRecording()` exactly like the original. The real teardown/rebuild is skipped
    /// under unit tests (the headless host has no live audio engine); the
    /// no-session-change contract is what the tests assert, and the hardware path is
    /// exercised by the executor integration task + manual checklist.
    ///
    /// "Capture active" is keyed on `captureMonitor`, NOT `recognitionRequest`:
    /// `stopRecording()` clears the monitor (and the engine stops) but deliberately
    /// leaves `recognitionRequest` in place, so a request-based guard would wrongly
    /// proceed after a recording ends — rebuilding a live engine that feeds an
    /// already-`endAudio()`'d request while not recording.
    func restartCapture() {
        guard captureMonitor != nil else {
            // Also the path when the engine never started (unusable input format):
            // no monitor was made, so the retry meant for a cold route cannot run.
            log("VoiceInput: restartCapture ignored — no active capture (isRecording=\(isRecording), engine=\(audioEngine == nil ? "none" : "present"), input=\(currentInputDescription())); if the capture never started, this retry does nothing")
            return
        }
        log("VoiceInput: restartCapture — rebuilding capture engine (F3 recovery)")
        guard !TestingEnvironment.isUnitTesting else { return }
        audioEngine?.stop()
        audioEngine?.inputNode.removeTap(onBus: 0)
        audioEngine = nil
        if !startCaptureEngine() {
            log("VoiceInput: restartCapture failed to start a fresh engine")
        }
    }

    /// Forward the monitor's first-non-silent-buffer signal to `onCaptureProducedAudio`
    /// on the main queue (the monitor fires it on the realtime audio thread; the session
    /// executor runs its reduce→apply on main). Internal so the forwarding contract is
    /// testable without a live audio route.
    func handleCaptureProducedAudio() {
        DispatchQueue.main.async { [weak self] in self?.onCaptureProducedAudio?() }
    }

    /// Log when the audio hardware changes under a capture (the input device was
    /// unplugged, a Bluetooth headset dropped or changed profile). The engine stops
    /// itself when that happens and nothing here reacts, so the recording goes on
    /// showing as live with no audio arriving. Logging only.
    private func observeConfigurationChanges(of engine: AVAudioEngine) {
        if let previous = configurationObserver {
            NotificationCenter.default.removeObserver(previous)
        }
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self, weak engine] _ in
            guard let self = self else { return }
            let format = engine?.inputNode.outputFormat(forBus: 0)
            self.log("⚠️ VoiceInput: audio device configuration changed (isRecording=\(self.isRecording), engineRunning=\(engine?.isRunning ?? false), buffers so far=\(self.capturedBufferCount), input now=\(self.currentInputDescription()), format=\(Int(format?.sampleRate ?? 0))Hz/\(format?.channelCount ?? 0)ch): nothing restarts the capture, so a recording in progress gets no more audio")
        }
    }

    func stopRecording() {
        if startWaitingForSpeechToStop {
            stopArrivedWhileStartWaiting = true
            log("⚠️ VoiceInput: stopRecording arrived while the start is still waiting for speech to stop: the microphone is not open yet and will open AFTER this stop")
        }
        #if os(macOS)
        // A recording stopped while its microphone is still opening must not start when the
        // build finally returns.
        cancelPendingCaptureStart()
        #endif
        tearDownCapture()
        startFinalTranscriberIfNeeded()

        #if os(iOS)
        // Do NOT deactivate the audio session here. HeadsetRemoteCommandManager re-asserts
        // .playAndRecord immediately after calling stopRecording(), and deactivating first
        // creates a race window where another app can seize the Now Playing slot. For
        // non-headset usage the session staying active in .playAndRecord is harmless.
        log("VoiceInput: stopRecording — session left active, category=\(AVAudioSession.sharedInstance().category.rawValue)")
        #endif

        log("VoiceInput: recording stopped (called from \(Self.callerSummary(Thread.callStackSymbols)))")
        // Weak, so the block is harmless if the manager is gone by the time it runs.
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.isRecording = false
            // Gate down — allow TTS to resume now that the mic is closed.
            self.voiceOutputManager?.isRecordingActive = false
            self.didRaiseRecordingGate = false
            // Note: onTranscriptionComplete callback is never set - handled by view layer instead
        }
    }

    /// Stop the engine and close the recognition request, synchronously. The part of
    /// stopping that is safe from `deinit`: it schedules nothing and touches no
    /// published state.
    private func tearDownCapture() {
        audioEngine?.stop()
        audioEngine?.inputNode.removeTap(onBus: 0)
        recognitionRequest?.endAudio()

        // Observability: report what the mic actually delivered this recording
        // (buffers / silent% / peak / firstAudio). "buffers=0" or a "never"/late
        // firstAudio measures a dead route or a Bluetooth HFP/SCO warm-up dead zone
        // directly. Snapshot-then-clear keeps this idempotent — a second call finds
        // no monitor and logs no duplicate summary. See findings F2/F3.
        if let stats = captureMonitor?.snapshot() {
            log("VoiceInput: capture summary — \(stats.summary)")
            captureMonitor = nil
        }
    }

    /// Readable name for an authorization status — the default description of this
    /// Objective-C enum is `SFSpeechRecognizerAuthorizationStatus(rawValue: 1)`.
    static func describe(_ status: SFSpeechRecognizerAuthorizationStatus) -> String {
        switch status {
        case .notDetermined: return "notDetermined"
        case .denied: return "denied"
        case .restricted: return "restricted"
        case .authorized: return "authorized"
        @unknown default: return "unknown(\(status.rawValue))"
        }
    }

    /// The symbols of the frames above the current function, nearest first, for the log
    /// line that says who stopped the mic. `callStackSymbols` rows look like
    /// `"3   Image   0x00000001 $s9VoiceCode… + 123"`; this keeps just the symbol (still
    /// mangled — pipe through `swift demangle`). Frame 0 is the function that asked, so
    /// it is skipped.
    static func callerSummary(_ symbols: [String], skip: Int = 1, count: Int = 3) -> String {
        let frames = symbols.dropFirst(skip).prefix(count).map { frame -> String in
            let parts = frame.split(separator: " ", omittingEmptySubsequences: true)
            return parts.count >= 4 ? String(parts[3]) : frame
        }
        return frames.isEmpty ? "unknown" : frames.joined(separator: " <- ")
    }

    /// Whether an input format can be handed to `installTap`. Pure, so the guard
    /// against the uncatchable invalid-format exception is testable without a route.
    static func isUsableCaptureFormat(sampleRate: Double, channelCount: UInt32) -> Bool {
        sampleRate > 0 && channelCount > 0
    }

    // MARK: - Cleanup

    deinit {
        // Release the recording gate ONLY if this instance currently owns it.
        // stopRecording() clears it via an async main-queue hop, but only when
        // isRecording is true; if we are deallocated during the stop-completion
        // window — after startRecording() raised the gate but before isRecording
        // flipped true — neither path runs and the gate would stick true on the
        // (surviving) VoiceOutputManager, suppressing ALL TTS until app relaunch.
        // The ownership check is essential because multiple VoiceInputManagers
        // share one VoiceOutputManager: an unconditional clear here would let a
        // non-recording manager's deallocation wipe the gate another manager
        // raised while actively recording, re-opening the feedback loop.
        if didRaiseRecordingGate {
            voiceOutputManager?.isRecordingActive = false
        }
        if let observer = configurationObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        // Tear the capture down directly. Do NOT call stopRecording() from here: it
        // (and any subclass override of it) schedules a main-queue block that
        // captures self, and capturing an object that is already deallocating does
        // not keep it alive. The block then runs against freed memory. That was a
        // segmentation fault in the app whenever a manager went away mid-recording
        // (seen as the Mac and iOS test hosts crashing in
        // "closure #1 in VoiceInputManager.stopRecording()").
        tearDownCapture()
    }
}

// MARK: - Capture observability

extension VoiceInputManager {
    /// Peak absolute sample value (0…1) across all channels of a float PCM buffer.
    /// Returns 0 for non-float buffers (the engine tap delivers float32). Used only
    /// for diagnostics, so an unconvertible format degrades to "silent" rather than
    /// failing — the device/format line still records what the route was.
    static func peakAmplitude(of buffer: AVAudioPCMBuffer) -> Float {
        guard let channelData = buffer.floatChannelData else { return 0 }
        let frameLength = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        var peak: Float = 0
        for channel in 0..<channelCount {
            let samples = channelData[channel]
            for frame in 0..<frameLength {
                peak = max(peak, abs(samples[frame]))
            }
        }
        return peak
    }

    /// Human-readable identity of the mic actually feeding recording. This is the
    /// crux of the headset-capture work: it tells us whether we are on the headset's
    /// HFP mic or the built-in device mic (the latter is useless when the phone is
    /// mounted on a dash while the user wears the headset). Diagnostics only.
    func currentInputDescription() -> String {
        #if os(iOS)
        let inputs = AVAudioSession.sharedInstance().currentRoute.inputs
        let described = inputs.map { "\($0.portName) [\($0.portType.rawValue)]" }
        return described.isEmpty ? "none" : described.joined(separator: ", ")
        #elseif os(macOS)
        return VoiceInputManager.defaultInputDeviceDescription()
        #else
        return "unknown"
        #endif
    }
}

#if os(macOS)
extension VoiceInputManager {
    /// Name + UID of the system default input device (CoreAudio). `AVAudioEngine`
    /// on macOS captures from this device, with no per-app override — so this is the
    /// mic recording will use. Diagnostics only.
    static func defaultInputDeviceDescription() -> String {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID
        )
        guard status == noErr, deviceID != AudioDeviceID(0) else {
            return "unknown (default-input status \(status))"
        }
        let name = deviceStringProperty(deviceID, kAudioObjectPropertyName) ?? "?"
        let uid = deviceStringProperty(deviceID, kAudioDevicePropertyDeviceUID) ?? "?"
        return "\(name) [uid=\(uid)]"
    }

    private static func deviceStringProperty(
        _ device: AudioDeviceID, _ selector: AudioObjectPropertySelector
    ) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.size)
        let status = withUnsafeMutablePointer(to: &value) { pointer -> OSStatus in
            AudioObjectGetPropertyData(device, &address, 0, nil, &size, pointer)
        }
        return status == noErr ? (value as String) : nil
    }
}
#endif

/// Pure, testable accumulator for mic-capture diagnostics and readiness. Fed one
/// sample per audio buffer; tracks whether the route is delivering buffers at all
/// (`bufferCount`), how many are silent, and how long until the first non-silent
/// buffer arrived. The "first audio" offset measures a Bluetooth HFP/SCO warm-up
/// dead zone directly; the buffer count distinguishes that live-but-silent dead zone
/// (F2) from a route that delivered NO buffers (F3). See findings F2/F3.
struct AudioCaptureStats: Equatable {
    /// Peak at/below this counts as silence (~ -46 dBFS). Speech peaks ~0.1–1.0;
    /// a true-silent HFP stream is ~0, so this cleanly separates the two.
    static let silenceThreshold: Float = 0.005

    private(set) var bufferCount = 0
    private(set) var silentBufferCount = 0
    private(set) var totalFrames = 0
    private(set) var peak: Float = 0
    /// Seconds from recording start to the first non-silent buffer; nil if none.
    private(set) var firstAudioOffset: TimeInterval?

    /// Accumulate one buffer. Returns true EXACTLY ONCE — on the buffer that is the
    /// first non-silent one — so a caller (the monitor) can emit a one-shot
    /// first-audio readiness signal without tracking the edge itself.
    @discardableResult
    mutating func record(peak bufferPeak: Float, frames: Int, offset: TimeInterval) -> Bool {
        bufferCount += 1
        totalFrames += frames
        peak = max(peak, bufferPeak)
        if bufferPeak <= Self.silenceThreshold {
            silentBufferCount += 1
            return false
        }
        if firstAudioOffset == nil {
            firstAudioOffset = offset
            return true
        }
        return false
    }

    var summary: String {
        let pct = bufferCount == 0 ? 0 : Int((Double(silentBufferCount) / Double(bufferCount)) * 100)
        let firstAudio = firstAudioOffset.map { String(format: "%.2fs", $0) } ?? "never"
        let peakStr = String(format: "%.4f", peak)
        return "buffers=\(bufferCount) frames=\(totalFrames) silent=\(pct)% peak=\(peakStr) firstAudio=\(firstAudio)"
    }
}

/// Thread-safe wrapper around `AudioCaptureStats`, fed from the realtime audio tap
/// and read both live (the executor's `captureGrace` timer checks `bufferCount`) and
/// at stop (`snapshot()` for the summary). The lock is held only for the trivial
/// accumulate/read, acceptable on the audio thread. `onFirstAudio` fires at most once,
/// the instant the first non-silent buffer arrives — the live readiness signal.
final class AudioCaptureMonitor {
    private let lock = NSLock()
    private var stats = AudioCaptureStats()
    private let startTime: TimeInterval
    /// Called once, on the first non-silent buffer, on the realtime audio thread
    /// (outside the lock). The owner hops to the main queue before acting.
    private let onFirstAudio: (() -> Void)?

    init(startTime: TimeInterval, onFirstAudio: (() -> Void)? = nil) {
        self.startTime = startTime
        self.onFirstAudio = onFirstAudio
    }

    func record(peak: Float, frames: Int, at now: TimeInterval) {
        lock.lock()
        let wasFirstAudio = stats.record(peak: peak, frames: frames, offset: now - startTime)
        lock.unlock()
        // Fire outside the lock: the callback may hop queues / touch the manager.
        if wasFirstAudio { onFirstAudio?() }
    }

    /// Live count of buffers delivered so far (the dead-route signal for F3).
    var bufferCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return stats.bufferCount
    }

    func snapshot() -> AudioCaptureStats {
        lock.lock()
        defer { lock.unlock() }
        return stats
    }
}
