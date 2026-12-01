// FinalTranscriber.swift
// A second recognizer that re-reads a finished recording. Apple's recognizer still shows the
// words live while Travis talks; when he stops, the recording is transcribed again by a model
// that runs on this machine and is told his vocabulary, and its text is the one sent.

import Foundation

/// Which recognizer writes the text that is sent.
enum SpeechRecognitionSettings {
    enum Engine: String, CaseIterable {
        /// Apple's speech recognizer (with the learned vocabulary as contextual phrases).
        case apple
        /// FluidAudio's on-device model re-reads the recording, boosted with the vocabulary.
        case onDevice
    }

    static let engineKey = "speechRecognitionEngine"

    /// The on-device model.
    enum OnDeviceModel: String, CaseIterable {
        /// Parakeet Ultra: the most accurate English in FluidAudio, including on harder audio.
        case ultra
        /// Bark 3.0 Clean: trained for dictation, leaves out fillers and false starts.
        case bark3Clean

        var displayName: String {
            switch self {
            case .ultra: return "Parakeet Ultra"
            case .bark3Clean: return "Bark 3.0 Clean"
            }
        }
    }

    static let onDeviceModelKey = "speechRecognitionOnDeviceModel"

    static func onDeviceModel(_ defaults: UserDefaults = .standard) -> OnDeviceModel {
        defaults.string(forKey: onDeviceModelKey).flatMap(OnDeviceModel.init(rawValue:)) ?? .ultra
    }

    static func setOnDeviceModel(_ model: OnDeviceModel, _ defaults: UserDefaults = .standard) {
        defaults.set(model.rawValue, forKey: onDeviceModelKey)
    }

    static func engine(_ defaults: UserDefaults = .standard) -> Engine {
        defaults.string(forKey: engineKey).flatMap(Engine.init(rawValue:)) ?? .apple
    }

    static func setEngine(_ engine: Engine, _ defaults: UserDefaults = .standard) {
        defaults.set(engine.rawValue, forKey: engineKey)
    }
}

/// What the second recognizer made of a recording.
struct FinalTranscript: Equatable {
    let text: String
    /// Learned terms it put into the text.
    let boostedTerms: [String]
    /// How long it took, from audio in to text out.
    let seconds: Double
}

protocol FinalTranscriber: AnyObject {
    /// Selected in Settings and loaded: worth recording audio for. Main queue.
    var isReadyToTranscribe: Bool { get }
    /// Transcribe mono samples at `sampleRate`. Nil when it fails or hears nothing.
    func transcribe(samples: [Float], sampleRate: Double, vocabulary: [String]) async -> FinalTranscript?
}

/// Copies the microphone's audio for the second recognizer. The audio tap appends from the
/// audio thread; the main queue drains it when the recording stops.
final class AudioSampleCollector {
    /// Longest recording kept. Past this the second recognizer is skipped and Apple's text is sent.
    static let maxSeconds: Double = 300

    private let lock = NSLock()
    private var samples: [Float] = []
    private var rate: Double = 0
    private var overflowed = false

    /// Append the first channel of a float buffer. Audio thread.
    func append(_ channel: UnsafePointer<Float>, count: Int, sampleRate: Double) {
        lock.lock()
        defer { lock.unlock() }
        guard !overflowed, count > 0 else { return }
        if rate == 0 { rate = sampleRate }
        guard rate == sampleRate else {
            // The input changed format mid-recording (a headset switching profile). The pieces
            // would play at the wrong speed; give the recording to Apple's recognizer instead.
            overflowed = true
            samples = []
            return
        }
        if Double(samples.count + count) > Self.maxSeconds * sampleRate {
            overflowed = true
            samples = []
            return
        }
        samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: count))
    }

    /// The audio so far and its rate, emptying the collector. Nil when there is none, or it
    /// could not be kept whole.
    func drain() -> (samples: [Float], sampleRate: Double)? {
        lock.lock()
        defer { lock.unlock() }
        let result = samples
        samples = []
        guard !overflowed, !result.isEmpty, rate > 0 else { return nil }
        return (result, rate)
    }

    var seconds: Double {
        lock.lock()
        defer { lock.unlock() }
        return rate > 0 ? Double(samples.count) / rate : 0
    }
}
