// FinalTranscriberTests.swift
// The second recognizer re-reads a finished recording; its text replaces Apple's when it has
// one, and the transcript is not handed out until it has finished (or given up).

import XCTest
@testable import VoiceCode

private final class FakeTranscriber: FinalTranscriber {
    var isReadyToTranscribe = true
    var result: FinalTranscript?
    var delay: TimeInterval = 0
    private(set) var received: (samples: [Float], sampleRate: Double, vocabulary: [String])?

    func transcribe(samples: [Float], sampleRate: Double, vocabulary: [String]) async -> FinalTranscript? {
        received = (samples, sampleRate, vocabulary)
        if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
        return result
    }
}

final class FinalTranscriberTests: XCTestCase {
    private var manager: VoiceInputManager!
    private var transcriber: FakeTranscriber!

    override func setUp() {
        super.setUp()
        manager = VoiceInputManager()
        transcriber = FakeTranscriber()
        manager.finalTranscriber = transcriber
        manager.vocabularyProvider = { ["nREPL", "tmux"] }
    }

    override func tearDown() {
        manager = nil
        transcriber = nil
        super.tearDown()
    }

    private func finalTranscript(timeout: TimeInterval = 5) -> String? {
        var text: String?
        let done = expectation(description: "final transcript")
        manager.awaitFinalTranscription { text = $0; done.fulfill() }
        wait(for: [done], timeout: timeout)
        return text
    }

    private func result(_ text: String) -> FinalTranscript {
        FinalTranscript(text: text, boostedTerms: [], seconds: 0.1)
    }

    /// A recording with audio for the second recognizer, stopped, and Apple's final result in.
    @discardableResult
    private func recordAndStop(appleText: String) -> Int {
        let generation = manager.beginRecognitionForTesting()
        manager.seedFinalTranscriberAudioForTesting(samples: [0.1, 0.2, 0.3], sampleRate: 48_000)
        manager.stopRecording()
        manager.applyRecognitionUpdate(generation: generation, transcription: appleText, settles: true)
        return generation
    }

    func testOnDeviceTextReplacesApples() {
        transcriber.result = result("Restart the nREPL")
        recordAndStop(appleText: "Restart the and rappel")
        XCTAssertEqual(finalTranscript(), "Restart the nREPL")
    }

    func testTranscriptWaitsForTheSecondRecognizer() {
        transcriber.result = result("open tmux")
        transcriber.delay = 0.5
        recordAndStop(appleText: "open tea mucks")
        XCTAssertFalse(manager.recognitionSettled, "Apple finished but the on-device model has not")
        XCTAssertEqual(finalTranscript(), "open tmux")
    }

    func testApplesTextIsSentWhenTheSecondRecognizerHasNone() {
        transcriber.result = nil
        recordAndStop(appleText: "hello there")
        XCTAssertEqual(finalTranscript(), "hello there")
    }

    func testApplesLaterResultDoesNotReplaceTheOnDeviceText() {
        transcriber.result = result("check the nREPL")
        let generation = manager.beginRecognitionForTesting()
        manager.seedFinalTranscriberAudioForTesting(samples: [0.1], sampleRate: 16_000)
        manager.stopRecording()
        // Let the on-device result land before Apple's final.
        let landed = expectation(description: "on-device result applied")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { landed.fulfill() }
        wait(for: [landed], timeout: 2)

        manager.applyRecognitionUpdate(generation: generation, transcription: "check the and rappel", settles: true)

        XCTAssertEqual(finalTranscript(), "check the nREPL")
    }

    func testTheRecognizerGetsTheAudioAndVocabulary() {
        transcriber.result = result("x")
        recordAndStop(appleText: "x")
        _ = finalTranscript()
        XCTAssertEqual(transcriber.received?.samples, [0.1, 0.2, 0.3])
        XCTAssertEqual(transcriber.received?.sampleRate, 48_000)
        XCTAssertEqual(transcriber.received?.vocabulary, ["nREPL", "tmux"])
    }

    func testWithoutRecordedAudioAppleAloneDecides() {
        transcriber.result = result("should not be used")
        let generation = manager.beginRecognitionForTesting()
        manager.stopRecording()
        manager.applyRecognitionUpdate(generation: generation, transcription: "plain apple", settles: true)
        XCTAssertEqual(finalTranscript(), "plain apple")
        XCTAssertNil(transcriber.received)
    }

    func testAResultForAnEarlierRecordingIsDropped() {
        let first = manager.beginRecognitionForTesting()
        _ = manager.beginRecognitionForTesting()
        manager.finishFinalTranscriber(generation: first, result: result("old"), audioSeconds: 1)
        XCTAssertNotEqual(manager.transcribedText, "old")
    }

    // MARK: - Audio collector

    func testCollectorKeepsAudioInOrder() {
        let collector = AudioSampleCollector()
        let first: [Float] = [1, 2]
        let second: [Float] = [3]
        first.withUnsafeBufferPointer { collector.append($0.baseAddress!, count: 2, sampleRate: 16_000) }
        second.withUnsafeBufferPointer { collector.append($0.baseAddress!, count: 1, sampleRate: 16_000) }

        let drained = collector.drain()

        XCTAssertEqual(drained?.samples, [1, 2, 3])
        XCTAssertEqual(drained?.sampleRate, 16_000)
        XCTAssertNil(collector.drain(), "draining empties it")
    }

    func testCollectorGivesUpWhenTheFormatChanges() {
        let collector = AudioSampleCollector()
        let samples: [Float] = [1, 2]
        samples.withUnsafeBufferPointer { collector.append($0.baseAddress!, count: 2, sampleRate: 48_000) }
        samples.withUnsafeBufferPointer { collector.append($0.baseAddress!, count: 2, sampleRate: 16_000) }
        XCTAssertNil(collector.drain())
    }

    func testCollectorGivesUpPastItsLimit() {
        let collector = AudioSampleCollector()
        let rate = 1_000.0
        let tooLong = [Float](repeating: 0, count: Int(AudioSampleCollector.maxSeconds * rate) + 1)
        tooLong.withUnsafeBufferPointer { collector.append($0.baseAddress!, count: $0.count, sampleRate: rate) }
        XCTAssertNil(collector.drain())
    }

    // MARK: - Settings

    func testAppleIsTheDefaultRecognizer() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "FinalTranscriberTests-\(UUID())"))
        XCTAssertEqual(SpeechRecognitionSettings.engine(defaults), .apple)
        SpeechRecognitionSettings.setEngine(.onDevice, defaults)
        XCTAssertEqual(SpeechRecognitionSettings.engine(defaults), .onDevice)
    }

    func testUltraIsTheDefaultOnDeviceModel() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "FinalTranscriberTests-\(UUID())"))
        XCTAssertEqual(SpeechRecognitionSettings.onDeviceModel(defaults), .ultra)
        SpeechRecognitionSettings.setOnDeviceModel(.bark3Clean, defaults)
        XCTAssertEqual(SpeechRecognitionSettings.onDeviceModel(defaults), .bark3Clean)
    }
}
