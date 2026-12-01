// OnDeviceSpeechRecognizerIntegrationTests.swift
// Downloads (about 510 MB, once) and runs the real on-device recognizer on speech made by the
// system voice. Skipped unless VOICECODE_ASR_INTEGRATION=1 reaches the test runner:
//   TEST_RUNNER_VOICECODE_ASR_INTEGRATION=1 make test-mac-class CLASS=OnDeviceSpeechRecognizerIntegrationTests

#if os(macOS) && canImport(FluidAudio)
import XCTest
import AVFoundation
@testable import VoiceCode

final class OnDeviceSpeechRecognizerIntegrationTests: XCTestCase {
    private var previousEngine: SpeechRecognitionSettings.Engine = .apple
    private var previousModel: SpeechRecognitionSettings.OnDeviceModel = .ultra

    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["VOICECODE_ASR_INTEGRATION"] == "1",
                          "set TEST_RUNNER_VOICECODE_ASR_INTEGRATION=1 to download and run the model")
        previousEngine = SpeechRecognitionSettings.engine()
        previousModel = SpeechRecognitionSettings.onDeviceModel()
    }

    override func tearDown() {
        SpeechRecognitionSettings.setEngine(previousEngine)
        SpeechRecognitionSettings.setOnDeviceModel(previousModel)
        OnDeviceSpeechRecognizer.shared.selectionChanged()
        super.tearDown()
    }

    /// The system voice saying `text`, as mono samples.
    private func speech(_ text: String) throws -> (samples: [Float], rate: Double) {
        let synthesizer = AVSpeechSynthesizer()
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: "en-US")
        var samples: [Float] = []
        var rate = 0.0
        let done = expectation(description: "speech written")
        var finished = false
        synthesizer.write(utterance) { buffer in
            guard let pcm = buffer as? AVAudioPCMBuffer, pcm.frameLength > 0 else {
                // The end can be signalled by more than one empty buffer.
                if !finished { finished = true; done.fulfill() }
                return
            }
            rate = pcm.format.sampleRate
            if let floats = pcm.floatChannelData?[0] {
                samples.append(contentsOf: UnsafeBufferPointer(start: floats, count: Int(pcm.frameLength)))
            } else if let ints = pcm.int16ChannelData?[0] {
                samples.append(contentsOf: UnsafeBufferPointer(start: ints, count: Int(pcm.frameLength)).map { Float($0) / 32768 })
            }
        }
        wait(for: [done], timeout: 30)
        guard !samples.isEmpty else { throw XCTSkip("the system voice produced no audio") }
        return (samples, rate)
    }

    func testUltraTranscribesSpeechWithTheLearnedVocabulary() async throws {
        try await transcribe(with: .ultra)
    }

    func testBarkCleanTranscribesSpeechWithTheLearnedVocabulary() async throws {
        try await transcribe(with: .bark3Clean)
    }

    private func transcribe(with model: SpeechRecognitionSettings.OnDeviceModel) async throws {
        let recognizer = OnDeviceSpeechRecognizer.shared
        await MainActor.run {
            SpeechRecognitionSettings.setEngine(.onDevice)
            SpeechRecognitionSettings.setOnDeviceModel(model)
            recognizer.selectionChanged()
        }
        let deadline = Date().addingTimeInterval(900)
        while await MainActor.run(body: { recognizer.state != .ready }), Date() < deadline {
            if case .failed(let message) = await MainActor.run(body: { recognizer.state }) {
                XCTFail("model failed to load: \(message)")
                return
            }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        let ready = await MainActor.run { recognizer.isReadyToTranscribe }
        XCTAssertTrue(ready)

        let audio = try speech("Please restart the backend, then check the Kokoro voice and the BlueParrott headset.")
        let plain = await recognizer.transcribe(samples: audio.samples, sampleRate: audio.rate, vocabulary: [])
        let boosted = await recognizer.transcribe(samples: audio.samples, sampleRate: audio.rate,
                                                  vocabulary: ["Kokoro", "BlueParrott", "nREPL", "tmux"])
        print("ASR integration [\(model.displayName)]: plain='\(plain?.text ?? "nil")' (\(plain?.seconds ?? -1)s)")
        print("ASR integration [\(model.displayName)]: boosted='\(boosted?.text ?? "nil")' terms=\(boosted?.boostedTerms ?? []) (\(boosted?.seconds ?? -1)s)")

        let text = try XCTUnwrap(boosted?.text).lowercased()
        XCTAssertTrue(text.contains("restart"), text)
        XCTAssertTrue(text.contains("headset"), text)
        XCTAssertLessThan(boosted?.seconds ?? 99, 5, "a short sentence should take well under the allowance")
    }
}
#endif
