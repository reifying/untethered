// OnDeviceSpeechRecognizer.swift
// The Mac's second recognizer (see FinalTranscriber): a FluidAudio Parakeet model running on the
// Neural Engine — Parakeet Ultra by default, or Bark 3.0 Clean (trained for dictation; drops "um",
// false starts and repeats). The learned vocabulary is applied with FluidAudio's CTC word
// spotter, which swaps in a term only where the audio supports it. Nothing leaves the Mac.

#if os(macOS) && canImport(FluidAudio)
import Foundation
import FluidAudio

final class OnDeviceSpeechRecognizer: ObservableObject, FinalTranscriber {
    static let shared = OnDeviceSpeechRecognizer()

    static func version(of model: SpeechRecognitionSettings.OnDeviceModel) -> AsrModelVersion {
        switch model {
        case .ultra: return .ultra
        case .bark3Clean: return .bark3Clean
        }
    }

    /// The model loaded (or being loaded). Main queue.
    private(set) var loadedModel: SpeechRecognitionSettings.OnDeviceModel?
    var modelName: String { (loadedModel ?? SpeechRecognitionSettings.onDeviceModel()).displayName }

    enum State: Equatable {
        /// Apple's recognizer is selected, or nothing has been loaded yet.
        case idle
        case downloading(Double)
        case loading
        case ready
        case failed(String)
    }

    /// Main queue.
    @Published private(set) var state: State = .idle

    private var asr: AsrManager?
    private var ctcModels: CtcModels?
    /// The boosting session for the last vocabulary, rebuilt when the vocabulary changes.
    private let boosting = BoostingCache()
    private var loadGeneration = 0
    private var started = false

    var isReadyToTranscribe: Bool {
        state == .ready && SpeechRecognitionSettings.engine() == .onDevice
    }

    // MARK: - Lifecycle

    /// Call once at launch. Does nothing under tests and previews.
    func start() {
        guard !started else { return }
        guard !TestingEnvironment.isUnitTesting, !TestingEnvironment.isUITesting, !TestingEnvironment.isPreview else { return }
        started = true
        prepareIfSelected()
    }

    /// The Settings choice (recognizer or model) changed.
    func selectionChanged() {
        if SpeechRecognitionSettings.engine() == .onDevice {
            started = true
            if let loadedModel, loadedModel != SpeechRecognitionSettings.onDeviceModel() {
                unload(reason: "\(loadedModel.displayName) replaced")
            }
            prepareIfSelected()
        } else if loadedModel != nil {
            unload(reason: "Apple's recognizer selected")
        }
    }

    func retry() {
        if case .failed = state { state = .idle }
        prepareIfSelected()
    }

    private func prepareIfSelected() {
        guard SpeechRecognitionSettings.engine() == .onDevice else { return }
        switch state {
        case .ready, .loading, .downloading: return
        case .idle, .failed: break
        }
        state = .downloading(0)
        loadGeneration += 1
        let generation = loadGeneration
        let model = SpeechRecognitionSettings.onDeviceModel()
        loadedModel = model
        log("Loading \(model.displayName) and the vocabulary spotter (a download of 500–700 MB the first time)")
        Task.detached(priority: .utility) { [weak self] in
            await self?.load(model: model, generation: generation)
        }
    }

    private func load(model: SpeechRecognitionSettings.OnDeviceModel, generation: Int) async {
        let began = Date()
        do {
            // Two downloads, reported as one bar: the recognizer, then the spotter (~100 MB).
            let models = try await AsrModels.downloadAndLoad(version: Self.version(of: model)) { [weak self] progress in
                self?.reportProgress(progress.fractionCompleted * 0.8, generation: generation)
            }
            let asr = AsrManager(config: .default)
            try await asr.loadModels(models)
            let ctc = try await CtcModels.downloadAndLoad(variant: .ctc110m) { [weak self] progress in
                self?.reportProgress(0.8 + progress.fractionCompleted * 0.2, generation: generation)
            }
            await MainActor.run {
                guard generation == self.loadGeneration else { return }
                self.asr = asr
                self.ctcModels = ctc
                self.state = .ready
                self.log(String(format: "\(model.displayName) ready in %.1fs", Date().timeIntervalSince(began)))
            }
        } catch {
            await MainActor.run {
                guard generation == self.loadGeneration else { return }
                self.state = .failed(error.localizedDescription)
                self.log("❌ \(model.displayName) failed to load: \(error.localizedDescription)")
            }
        }
    }

    private func reportProgress(_ fraction: Double, generation: Int) {
        DispatchQueue.main.async {
            guard generation == self.loadGeneration else { return }
            switch self.state {
            case .downloading(let shown) where fraction - shown >= 0.01 || fraction >= 1:
                self.state = .downloading(fraction)
            case .downloading:
                break
            default:
                return
            }
            if fraction >= 1 { self.state = .loading }
        }
    }

    private func unload(reason: String) {
        loadGeneration += 1
        let name = modelName
        loadedModel = nil
        asr = nil
        ctcModels = nil
        let boosting = self.boosting
        Task { await boosting.clear() }
        state = .idle
        log("\(name) unloaded (\(reason))")
    }

    // MARK: - FinalTranscriber

    func transcribe(samples: [Float], sampleRate: Double, vocabulary: [String]) async -> FinalTranscript? {
        let (asr, ctc): (AsrManager?, CtcModels?) = await MainActor.run { (self.asr, self.ctcModels) }
        guard let asr else { return nil }
        let began = Date()
        do {
            let audio = sampleRate == 16_000
                ? samples
                : try AudioConverter(sampleRate: 16_000).resample(samples, from: sampleRate)
            var decoderState = TdtDecoderState.make(decoderLayers: await asr.decoderLayerCount)
            let result = try await asr.transcribe(audio, decoderState: &decoderState)
            var text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            var boosted: [String] = []
            if let ctc, !vocabulary.isEmpty, !text.isEmpty,
               let session = await boosting.session(for: vocabulary, ctcModels: ctc, log: log),
               let output = await session.rescore(text: text, tokenTimings: result.tokenTimings ?? [], audioSamples: audio) {
                if output.wasModified {
                    text = output.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    boosted = output.replacements.compactMap { $0.shouldReplace ? $0.replacementWord : nil }
                }
            }
            guard !text.isEmpty else { return nil }
            return FinalTranscript(text: text, boostedTerms: boosted, seconds: Date().timeIntervalSince(began))
        } catch {
            let name = await MainActor.run { self.modelName }
            log("❌ \(name) could not transcribe \(String(format: "%.1f", Double(samples.count) / max(sampleRate, 1)))s of audio: \(error.localizedDescription)")
            return nil
        }
    }

    fileprivate func log(_ message: String) {
        LogManager.shared.log(message, category: "OnDeviceSpeech")
    }
}

/// One vocabulary boosting session, kept while the vocabulary stays the same.
private actor BoostingCache {
    private var terms: [String]?
    private var session: VocabularyBoostingSession?

    func session(for vocabulary: [String], ctcModels: CtcModels,
                 log: @escaping (String) -> Void) async -> VocabularyBoostingSession? {
        // Built (or failed) for this vocabulary already: don't build it again for every recording.
        if vocabulary == terms { return session }
        do {
            let context = CustomVocabularyContext(terms: vocabulary.map { CustomVocabularyTerm(text: $0) })
            let made = try await VocabularyBoostingSession(vocabulary: context, ctcModels: ctcModels)
            terms = vocabulary
            session = made
            log("Vocabulary spotter ready with \(made.vocabulary.terms.count) of \(vocabulary.count) terms")
            return made
        } catch {
            log("❌ Vocabulary spotter could not be built: \(error.localizedDescription); transcribing without it")
            terms = vocabulary
            session = nil
            return nil
        }
    }

    func clear() {
        terms = nil
        session = nil
    }
}
#endif
