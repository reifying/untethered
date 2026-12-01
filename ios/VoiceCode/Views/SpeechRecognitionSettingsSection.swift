// SpeechRecognitionSettingsSection.swift
// Settings (Mac): which recognizer writes the sent text, and the vocabulary learned from the
// sessions. See FinalTranscriber and SpeechVocabulary.

#if os(macOS) && canImport(FluidAudio)
import SwiftUI

struct SpeechRecognitionSettingsSection: View {
    @ObservedObject private var recognizer = OnDeviceSpeechRecognizer.shared
    @ObservedObject private var vocabulary = SpeechVocabularyStore.shared
    @AppStorage(SpeechRecognitionSettings.engineKey) private var engineChoice = SpeechRecognitionSettings.Engine.apple.rawValue
    @AppStorage(SpeechRecognitionSettings.onDeviceModelKey) private var modelChoice = SpeechRecognitionSettings.OnDeviceModel.ultra.rawValue
    @State private var showsTerms = false

    var body: some View {
        Section(header: Text("Speech Recognition"), footer: Text(footer)) {
            Picker("Recognizer", selection: $engineChoice) {
                Text("Apple").tag(SpeechRecognitionSettings.Engine.apple.rawValue)
                Text("On-device (FluidAudio)").tag(SpeechRecognitionSettings.Engine.onDevice.rawValue)
            }
            .onChange(of: engineChoice) { _, _ in recognizer.selectionChanged() }

            if engineChoice == SpeechRecognitionSettings.Engine.onDevice.rawValue {
                Picker("Model", selection: $modelChoice) {
                    Text("Parakeet Ultra — most accurate").tag(SpeechRecognitionSettings.OnDeviceModel.ultra.rawValue)
                    Text("Bark 3.0 Clean — drops fillers, no punctuation").tag(SpeechRecognitionSettings.OnDeviceModel.bark3Clean.rawValue)
                }
                .onChange(of: modelChoice) { _, _ in recognizer.selectionChanged() }
                HStack {
                    Text("Status")
                    Spacer()
                    if case .downloading(let fraction) = recognizer.state {
                        ProgressView(value: fraction).frame(width: 120)
                    } else if recognizer.state == .loading {
                        ProgressView().controlSize(.small).padding(.trailing, 4)
                    }
                    Text(statusText)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.trailing)
                }
                if case .failed = recognizer.state {
                    Button("Retry") { recognizer.retry() }
                }
            }

            HStack {
                Text("Learned vocabulary")
                Spacer()
                if vocabulary.isLearning { ProgressView().controlSize(.small).padding(.trailing, 4) }
                Text(vocabularyStatus).foregroundColor(.secondary)
                Button("Learn Again") { vocabulary.learn() }
                    .disabled(vocabulary.isLearning)
            }
            if !vocabulary.terms.isEmpty {
                DisclosureGroup("Terms", isExpanded: $showsTerms) {
                    Text(vocabulary.terms.joined(separator: ", "))
                        .font(.callout)
                        .foregroundColor(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private var statusText: String {
        switch recognizer.state {
        case .idle: return "Not loaded"
        case .downloading(let fraction): return "Downloading \(Int(fraction * 100))%"
        case .loading: return "Loading"
        case .ready: return "Ready"
        case .failed(let message): return "Failed: \(message)"
        }
    }

    private var vocabularyStatus: String {
        guard let updated = vocabulary.updatedAt else { return "Not learned yet" }
        let when = updated.formatted(date: .abbreviated, time: .shortened)
        return "\(vocabulary.terms.count) terms, \(when)"
    }

    private var footer: String {
        if engineChoice == SpeechRecognitionSettings.Engine.onDevice.rawValue {
            return "Apple's recognizer still shows the words as you speak. When you stop, \(recognizer.modelName) reads the recording again on this Mac, with the learned terms, and its text is sent. Nothing leaves the Mac. The first use of a model downloads 500–700 MB."
        }
        return "Apple's recognizer is given the learned terms (project, tool and file names from your sessions) as words to expect."
    }
}
#endif
