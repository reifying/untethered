// MacSettingsView.swift
// Tabbed macOS Settings scene following native macOS conventions

#if os(macOS)
import SwiftUI

struct MacSettingsView: View {
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var client: VoiceCodeClient
    @EnvironmentObject var voiceOutput: VoiceOutputManager

    var body: some View {
        TabView {
            GeneralSettingsTab()
                .tabItem {
                    Label("General", systemImage: "gear")
                }

            ConnectionSettingsTab(
                onServerChange: { newURL in
                    client.updateServerURL(newURL)
                },
                onAPIKeyChanged: {
                    client.disconnect()
                    client.connect()
                }
            )
            .tabItem {
                Label("Connection", systemImage: "network")
            }

            VoiceSettingsTab()
                .tabItem {
                    Label("Voice", systemImage: "waveform")
                }

            AdvancedSettingsTab()
                .tabItem {
                    Label("Advanced", systemImage: "slider.horizontal.3")
                }

            HeadsetSettingsTab()
                .tabItem {
                    Label("Headset", systemImage: "headphones")
                }

            DrivingSettingsTab()
                .tabItem {
                    Label("Driving", systemImage: "car.fill")
                }
        }
        .frame(width: 500, height: 450)
    }
}

// MARK: - General Settings Tab

struct GeneralSettingsTab: View {
    @EnvironmentObject var settings: AppSettings

    var body: some View {
        Form {
            Section("Recent Sessions") {
                Stepper("Show \(settings.recentSessionsLimit) recent sessions",
                        value: $settings.recentSessionsLimit, in: 1...20)
            }

            Section("Queue") {
                Toggle("Enable session queue", isOn: $settings.queueEnabled)
                Toggle("Enable priority queue", isOn: $settings.priorityQueueEnabled)
            }

            Section("Provider") {
                Picker("Default Provider", selection: $settings.defaultProvider) {
                    Text("Claude").tag("claude")
                    Text("Copilot").tag("copilot")
                    Text("Cursor").tag("cursor")
                    Text("OpenCode").tag("opencode")
                }
                Text("AI provider used for new sessions")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section("Resources") {
                TextField("Storage location", text: $settings.resourceStorageLocation)
                    .textFieldStyle(.roundedBorder)
                Text("Directory where uploaded files will be saved on the backend")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .formStyle(.grouped)
        .padding()
    }
}

// MARK: - Connection Settings Tab

struct ConnectionSettingsTab: View {
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var client: VoiceCodeClient

    let onServerChange: (String) -> Void
    let onAPIKeyChanged: () -> Void

    @State private var testingConnection = false
    @State private var testResult: String?
    @State private var testSuccess = false
    @State private var apiKeyInput: String = ""
    @State private var apiKeyError: String?
    @State private var hasKey: Bool = false
    @State private var showingDeleteConfirmation = false
    /// The address last applied from this tab. Nil until Apply is pressed; until
    /// then the address the client is using is the one to compare with.
    @State private var appliedServerURL: String?

    /// Whether the address typed here differs from the one the client is using.
    private var serverSettingsChanged: Bool {
        MacSettingsView.serverNeedsApply(entered: settings.fullServerURL,
                                         inUse: appliedServerURL ?? client.currentServerURL)
    }

    var body: some View {
        Form {
            Section("Server") {
                TextField("Server address", text: $settings.serverURL)
                    .textFieldStyle(.roundedBorder)

                TextField("Port", text: $settings.serverPort)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 120)

                HStack {
                    Text("URL: \(settings.fullServerURL)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                    if serverSettingsChanged {
                        Button("Apply") {
                            appliedServerURL = settings.fullServerURL
                            onServerChange(settings.fullServerURL)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }
            }

            Section("Authentication") {
                if hasKey {
                    HStack {
                        Image(systemName: "checkmark.shield.fill")
                            .foregroundColor(.green)
                        Text("API Key Configured")
                        Spacer()
                        if let key = KeychainManager.shared.retrieveAPIKey() {
                            Text(MacSettingsView.maskedKey(key))
                                .font(.system(.footnote, design: .monospaced))
                                .foregroundColor(.secondary)
                        }
                    }

                    Button(role: .destructive) {
                        showingDeleteConfirmation = true
                    } label: {
                        Text("Delete Key")
                    }
                } else {
                    HStack {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.orange)
                        Text("API Key Required")
                    }

                    SecureField("Paste API key", text: $apiKeyInput)
                        .textFieldStyle(.roundedBorder)

                    if let error = apiKeyError {
                        Text(error)
                            .foregroundColor(.red)
                            .font(.caption)
                    }

                    Button("Save Key") {
                        saveAPIKey()
                    }
                    .disabled(apiKeyInput.isEmpty)
                }
            }

            Section("Test") {
                HStack {
                    Button("Test Connection") {
                        testConnection()
                    }
                    .disabled(testingConnection)

                    if testingConnection {
                        ProgressView()
                            .controlSize(.small)
                    } else if let result = testResult {
                        Image(systemName: testSuccess ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .foregroundColor(testSuccess ? .green : .red)
                        Text(result)
                            .font(.caption)
                            .foregroundColor(testSuccess ? .green : .red)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .padding()
        .onAppear {
            hasKey = KeychainManager.shared.hasAPIKey()
            // Not the typed values: this runs again each time the tab is shown, and
            // taking them as "applied" hid the Apply button for an address that was
            // typed but never applied. The client went on using the old address
            // with nothing on screen to say so.
            appliedServerURL = nil
        }
        .alert("Delete API Key?", isPresented: $showingDeleteConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                deleteAPIKey()
            }
        } message: {
            Text("You will need to re-enter the API key to connect to the backend.")
        }
    }

    private func testConnection() {
        testingConnection = true
        testResult = nil

        settings.testConnection { success, message in
            testingConnection = false
            testSuccess = success
            testResult = message
        }
    }

    private func saveAPIKey() {
        apiKeyError = nil

        guard KeychainManager.shared.isValidAPIKeyFormat(apiKeyInput) else {
            apiKeyError = "Invalid format. Must start with 'untethered-' and be 43 characters."
            LogManager.shared.log("API key rejected in Mac Settings: \(KeychainManager.describeRejectedAPIKey(apiKeyInput))", category: "APIKey")
            return
        }

        do {
            try KeychainManager.shared.saveAPIKey(apiKeyInput)
            apiKeyInput = ""
            hasKey = true
            onAPIKeyChanged()
        } catch {
            apiKeyError = "Failed to save: \(error.localizedDescription)"
        }
    }

    private func deleteAPIKey() {
        do {
            try KeychainManager.shared.deleteAPIKey()
            hasKey = false
            onAPIKeyChanged()
        } catch {
            apiKeyError = "Failed to delete: \(error.localizedDescription)"
        }
    }
}

// MARK: - Voice Settings Tab

struct VoiceSettingsTab: View {
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var voiceOutput: VoiceOutputManager

    @State private var previewingVoice = false

    var body: some View {
        Form {
            #if canImport(FluidAudio)
            NeuralVoiceSettingsSection(voiceOutputManager: voiceOutput)
            #endif
            #if canImport(FluidAudio)
            SpeechRecognitionSettingsSection()
            #endif

            Section("Voice Selection") {
                Picker("Voice", selection: $settings.selectedVoiceIdentifier) {
                    Text("System Default").tag(nil as String?)
                    if !AppSettings.premiumVoices.isEmpty {
                        Text("All Premium Voices").tag(AppSettings.allPremiumVoicesIdentifier as String?)
                    }
                    ForEach(AppSettings.availableVoices, id: \.identifier) { voice in
                        Text(voice.name).tag(voice.identifier as String?)
                    }
                }

                if settings.selectedVoiceIdentifier == AppSettings.allPremiumVoicesIdentifier {
                    let premiumCount = AppSettings.premiumVoices.count
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Rotates between \(premiumCount) premium voice\(premiumCount == 1 ? "" : "s")")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Text("Each project uses a consistent voice")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                } else if let selectedId = settings.selectedVoiceIdentifier,
                          let voice = AppSettings.availableVoices.first(where: { $0.identifier == selectedId }) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Quality: \(voice.quality)")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Text("Language: \(voice.language)")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }

                Button(action: previewVoice) {
                    HStack {
                        Text("Preview Voice")
                        Spacer()
                        if previewingVoice {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "speaker.wave.2.fill")
                        }
                    }
                }
                .disabled(previewingVoice)
            }

            Section("Keyboard Shortcut") {
                HStack {
                    Text("Push-to-talk:")
                    Spacer()
                    Text("Option + Space")
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.secondary.opacity(0.2))
                        .cornerRadius(4)
                        .font(.system(.body, design: .monospaced))
                }
            }

            Section("Mute") {
                Toggle("Mute voice output", isOn: $voiceOutput.isMuted)
                Text("When muted, speech is silently ignored (Cmd+Shift+M)")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .formStyle(.grouped)
        .padding()
    }

    private func previewVoice() {
        previewingVoice = true

        let previewText = "Hello! This is a preview of the selected voice. Premium voices sound more natural and expressive."
        // Preview the selected Apple voice, even when Kokoro reads replies.
        voiceOutput.speakWithAppleVoice(previewText, voiceIdentifier: settings.selectedVoiceIdentifier)

        DispatchQueue.main.asyncAfter(deadline: .now() + 8.0) {
            previewingVoice = false
        }
    }
}

// MARK: - Advanced Settings Tab

struct AdvancedSettingsTab: View {
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var client: VoiceCodeClient

    var body: some View {
        Form {
            Section("Message Size") {
                Stepper("Max size: \(settings.maxMessageSizeKB) KB",
                        value: $settings.maxMessageSizeKB, in: 50...250, step: 10)
                Text("Large responses will be truncated. iOS has a 256 KB limit.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section("System Prompt") {
                TextEditor(text: $settings.systemPrompt)
                    .frame(minHeight: 100)
                    .font(.body)
                Text("Custom instructions appended to Claude's system prompt")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .formStyle(.grouped)
        .padding()
        .onChange(of: settings.maxMessageSizeKB) { newValue in
            client.sendMaxMessageSize(newValue)
        }
    }
}

// MARK: - Headset Settings Tab

struct HeadsetSettingsTab: View {
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var voiceOutput: VoiceOutputManager
    @EnvironmentObject var headsetManager: HeadsetRemoteCommandManager

    var body: some View {
        Form {
            Section("Headset Mode") {
                Toggle("Enable headset control", isOn: $settings.headsetModeEnabled)
                Text("Registers VoiceCode as the active media app so Bluetooth headset buttons control recording.")
                    .font(.caption)
                    .foregroundColor(.secondary)

                Toggle("BlueParrott button", isOn: $settings.blueParrottEnabled)
                Text("Use the programmable BlueParrott button via CoreBluetooth. Hold to talk, release to send. Works independently of headset control above.")
                    .font(.caption)
                    .foregroundColor(.secondary)

                if settings.headsetModeEnabled || settings.blueParrottEnabled {
                    Toggle("Auto-send on recording stop", isOn: $settings.headsetAutoSend)

                    Toggle("Audible cues", isOn: $settings.headsetAudibleCuesEnabled)
                    Text("Play short in-ear tones for recording started, prompt sent, and failures so you get eyes-free confirmation while driving.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            if settings.headsetModeEnabled {
                if voiceOutput.isMuted {
                    Section {
                        Label("Voice output is muted — headset responses will be silent. Unmute with ⌘⇧M.",
                              systemImage: "exclamationmark.triangle.fill")
                            .foregroundColor(.orange)
                    }
                }

                Section("Status") {
                    LabeledContent("State") {
                        Text(headsetManager.state.description)
                    }
                    LabeledContent("Now Playing") {
                        Text(headsetManager.isActive ? "Claimed" : "Not claimed")
                    }
                    Button("Reclaim Now-Playing Slot") {
                        headsetManager.reclaimNowPlaying()
                    }
                    .help("Re-register as the media app if another app (e.g. Spotify) took the slot")
                }
            }
        }
        .formStyle(.grouped)
        .padding()
    }
}

// MARK: - Driving Settings Tab

struct DrivingSettingsTab: View {
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var drivingMode: DrivingModeController

    var body: some View {
        Form {
            Section("Driving Mode") {
                Toggle("Driving mode", isOn: Binding(
                    get: { drivingMode.isActive },
                    set: { on in
                        if on { drivingMode.enter() } else { drivingMode.exit() }
                    }
                ))
                Text("Fills the screen with one large band per recent reply. Click a band to hear that reply again. Everything else is done from the headset. Stays on, across restarts, until you turn it off (⌘⇧D).")
                    .font(.caption)
                    .foregroundColor(.secondary)

                Stepper("Replies offered for replay: \(settings.drivingReplayCount)",
                        value: $settings.drivingReplayCount,
                        in: DrivingModeLayout.minReplayCount...DrivingModeLayout.maxReplayCount)

                Toggle("Keep the driving window above other windows", isOn: $settings.drivingKeepOnTop)
            }

            Section("Headset buttons") {
                ForEach(Self.buttonMap, id: \.0) { gesture, action in
                    LabeledContent(gesture) {
                        Text(action)
                            .multilineTextAlignment(.trailing)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .padding()
    }

    /// What each headset gesture does. The same on the driving screen and off it.
    static let buttonMap: [(String, String)] = [
        ("Hold", "Talk while held; release sends"),
        ("Press", "Start talking, or stop and send. While a reply is read: stop reading"),
        ("Double press", "While a reply is read: skip to the next. Otherwise: repeat the last reply"),
        ("Triple press (previous track)", "Repeat the last reply")
    ]
}

// MARK: - Helpers

extension MacSettingsView {
    /// Whether the Apply button should show: the address typed differs from the one
    /// the client is connected (or connecting) to.
    static func serverNeedsApply(entered: String, inUse: String) -> Bool {
        entered != inUse
    }

    static func maskedKey(_ key: String) -> String {
        guard key.count > 8 else { return key }
        let prefix = String(key.prefix(4))
        let suffix = String(key.suffix(4))
        return "\(prefix)...\(suffix)"
    }
}
#endif
