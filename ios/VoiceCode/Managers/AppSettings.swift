// AppSettings.swift
// Server configuration and app settings

import Foundation
import Combine
import AVFoundation

class AppSettings: ObservableObject {
    /// Special identifier for "All Premium Voices" rotation mode
    static let allPremiumVoicesIdentifier = "com.voicecode.all-premium-voices"

    private let appGroupID = "group.com.910labs.untethered.resources"
    private var sharedDefaults: UserDefaults? {
        UserDefaults(suiteName: appGroupID)
    }
    private var cancellables = Set<AnyCancellable>()

    @Published var serverURL: String
    @Published var serverPort: String

    @Published var selectedVoiceIdentifier: String? {
        didSet {
            if let identifier = selectedVoiceIdentifier {
                UserDefaults.standard.set(identifier, forKey: "selectedVoiceIdentifier")
            } else {
                UserDefaults.standard.removeObject(forKey: "selectedVoiceIdentifier")
            }
        }
    }

    @Published var continuePlaybackWhenLocked: Bool {
        didSet {
            UserDefaults.standard.set(continuePlaybackWhenLocked, forKey: "continuePlaybackWhenLocked")
        }
    }

    @Published var recentSessionsLimit: Int {
        didSet {
            UserDefaults.standard.set(recentSessionsLimit, forKey: "recentSessionsLimit")
        }
    }

    @Published var notifyOnResponse: Bool {
        didSet {
            UserDefaults.standard.set(notifyOnResponse, forKey: "notifyOnResponse")
            LogManager.shared.log("notifyOnResponse set to \(notifyOnResponse). Nothing reads this setting: notifications are posted or not regardless of it", category: "AppSettings")
        }
    }

    @Published var resourceStorageLocation: String {
        didSet {
            UserDefaults.standard.set(resourceStorageLocation, forKey: "resourceStorageLocation")
            sharedDefaults?.set(resourceStorageLocation, forKey: "resourceStorageLocation")
        }
    }

    @Published var queueEnabled: Bool {
        didSet {
            UserDefaults.standard.set(queueEnabled, forKey: "queueEnabled")
        }
    }

    @Published var priorityQueueEnabled: Bool {
        didSet {
            UserDefaults.standard.set(priorityQueueEnabled, forKey: "priorityQueueEnabled")
        }
    }

    @Published var respectSilentMode: Bool {
        didSet {
            UserDefaults.standard.set(respectSilentMode, forKey: "respectSilentMode")
        }
    }

    @Published var systemPrompt: String

    @Published var maxMessageSizeKB: Int {
        didSet {
            UserDefaults.standard.set(maxMessageSizeKB, forKey: "maxMessageSizeKB")
        }
    }

    /// Default AI provider for new sessions. Values: "claude", "copilot", "cursor", "opencode"
    @Published var defaultProvider: String {
        didSet {
            UserDefaults.standard.set(defaultProvider, forKey: "defaultProvider")
        }
    }

    #if os(macOS)
    /// Last used working directory for menu bar quick prompt
    @Published var lastUsedDirectory: String? {
        didSet {
            if let dir = lastUsedDirectory {
                UserDefaults.standard.set(dir, forKey: "lastUsedDirectory")
                addToRecentDirectories(dir)
            } else {
                UserDefaults.standard.removeObject(forKey: "lastUsedDirectory")
            }
        }
    }

    /// Recent working directories for menu bar directory picker
    @Published var recentDirectories: [String] {
        didSet {
            UserDefaults.standard.set(recentDirectories, forKey: "recentDirectories")
        }
    }

    /// Add a directory to the recent list (max 10, most recent first)
    func addToRecentDirectories(_ directory: String) {
        var dirs = recentDirectories
        dirs.removeAll { $0 == directory }
        dirs.insert(directory, at: 0)
        if dirs.count > 10 {
            dirs = Array(dirs.prefix(10))
        }
        recentDirectories = dirs
    }

    /// Whether the Mac app is in driving mode (see notes/mac-driving-mode.md).
    /// Persisted, so an app that is relaunched mid-drive, after a crash or a
    /// restart, comes back in the mode without anyone touching the screen.
    @Published var drivingModeEnabled: Bool {
        didSet {
            UserDefaults.standard.set(drivingModeEnabled, forKey: "drivingModeEnabled")
        }
    }

    /// How many recent replies the driving screen offers for replay (1 to 5).
    @Published var drivingReplayCount: Int {
        didSet {
            UserDefaults.standard.set(drivingReplayCount, forKey: "drivingReplayCount")
        }
    }

    /// The session driving mode last drove, so a relaunch resumes the same one.
    @Published var drivingSessionId: UUID? {
        didSet {
            if let id = drivingSessionId {
                UserDefaults.standard.set(id.uuidString.lowercased(), forKey: "drivingSessionId")
            } else {
                UserDefaults.standard.removeObject(forKey: "drivingSessionId")
            }
        }
    }

    /// Whether the driving window floats above other apps' windows, so nothing
    /// can cover the replay tiles during a drive.
    @Published var drivingKeepOnTop: Bool {
        didSet {
            UserDefaults.standard.set(drivingKeepOnTop, forKey: "drivingKeepOnTop")
        }
    }
    #endif

    /// When true, registers with MPRemoteCommandCenter so headset buttons control recording.
    /// Defaults to false to avoid claiming the now-playing slot unexpectedly.
    @Published var headsetModeEnabled: Bool {
        didSet {
            UserDefaults.standard.set(headsetModeEnabled, forKey: "headsetModeEnabled")
        }
    }

    /// When true, recording stop automatically sends transcription without user confirmation.
    /// Only applies to headset-initiated recordings. Defaults to true — headset mode without
    /// auto-send is unusable.
    @Published var headsetAutoSend: Bool {
        didSet {
            UserDefaults.standard.set(headsetAutoSend, forKey: "headsetAutoSend")
        }
    }

    /// When true, plays short audible earcons through the headset for hands-free state
    /// changes (recording started, prompt sent, failure). Gates all earcon playback and is
    /// silent on the desktop. Defaults to false — ship off until Phase 1 is validated on
    /// hardware (see docs/design/macos-headset-audible-feedback.md §6 Rollback).
    @Published var headsetAudibleCuesEnabled: Bool {
        didSet {
            UserDefaults.standard.set(headsetAudibleCuesEnabled, forKey: "headsetAudibleCuesEnabled")
        }
    }

    /// When true, connects to a BlueParrott headset via the BPHeadset SDK and routes the
    /// programmable button to start/stop recording. Independent of headsetModeEnabled —
    /// button events arrive over BLE, not AVRCP.
    @Published var blueParrottEnabled: Bool {
        didSet {
            UserDefaults.standard.set(blueParrottEnabled, forKey: "blueParrottEnabled")
        }
    }

    /// BlueParrott BLE peripheral identifier, persisted across launches so the conn
    /// executor can `retrievePeripherals(withIdentifiers:)` + `connect()` instead of
    /// waiting ~50s for an advertisement. Stored as a UUID string; reads validate-parse
    /// (nil when the key is absent or the stored string isn't a valid UUID).
    @Published var blueParrottPeripheralID: UUID? {
        didSet {
            if let id = blueParrottPeripheralID {
                UserDefaults.standard.set(id.uuidString, forKey: "blueParrottPeripheralID")
            } else {
                UserDefaults.standard.removeObject(forKey: "blueParrottPeripheralID")
            }
        }
    }

    /// Persist the BlueParrott peripheral identifier (the executor's `.persistIdentifier`
    /// effect, fired when the button service is subscribed).
    func setBlueParrottPeripheralID(_ id: UUID) {
        blueParrottPeripheralID = id
    }

    /// Clear the saved BlueParrott peripheral identifier. Stale-id hygiene: called when
    /// `retrievePeripherals(withIdentifiers:)` returns empty or the connect watchdog
    /// fires, so a re-paired/reset headset self-heals back to the scan path.
    func clearBlueParrottPeripheralID() {
        blueParrottPeripheralID = nil
    }

    var fullServerURL: String {
        let cleanURL = serverURL.trimmingCharacters(in: .whitespaces)
        let cleanPort = serverPort.trimmingCharacters(in: .whitespaces)
        return "ws://\(cleanURL):\(cleanPort)"
    }

    /// Returns true if the server has been configured (non-empty address and numeric port)
    var isServerConfigured: Bool {
        let cleanURL = serverURL.trimmingCharacters(in: .whitespaces)
        let cleanPort = serverPort.trimmingCharacters(in: .whitespaces)
        return !cleanURL.isEmpty && Int(cleanPort) != nil
    }

    // Cache for voices to avoid blocking main thread
    private static var cachedAvailableVoices: [(identifier: String, name: String, quality: String, language: String)]?
    private static var cachedPremiumVoices: [(identifier: String, name: String, quality: String, language: String)]?

    /// Pre-load voices asynchronously to avoid blocking the main thread later
    static func preloadVoices() {
        DispatchQueue.global(qos: .userInitiated).async {
            // Trigger voice loading and caching
            _ = Self.availableVoices
            _ = Self.premiumVoices
            LogManager.shared.log("🎙️ Voices pre-loaded and cached", category: "AppSettings")
        }
    }

    // Get available voices sorted by quality (premium first)
    static var availableVoices: [(identifier: String, name: String, quality: String, language: String)] {
        // Return cached value if available
        if let cached = cachedAvailableVoices {
            return cached
        }

        let allVoices = AVSpeechSynthesisVoice.speechVoices()

        // Debug: Print all available voices
        LogManager.shared.log("🎙️ Total voices available: \(allVoices.count)", category: "AppSettings")
        for voice in allVoices.prefix(5) {
            LogManager.shared.log("  - \(voice.name) (\(voice.quality.displayName)) [\(voice.language)] - \(voice.identifier)", category: "AppSettings")
        }

        let voices = allVoices
            // More flexible English filter - include en-US, en-GB, en-AU, etc.
            .filter {
                let lang = $0.language.lowercased()
                return lang.hasPrefix("en-") || lang == "en"
            }
            // Only show Premium and Enhanced voices (exclude default quality)
            .filter { $0.quality != .default }
            .sorted { voice1, voice2 in
                // Sort by quality: premium > enhanced > default
                let quality1 = voice1.quality.sortOrder
                let quality2 = voice2.quality.sortOrder
                if quality1 != quality2 {
                    return quality1 < quality2
                }
                // Then by name
                return voice1.name < voice2.name
            }
            .map { voice in
                let qualityName = voice.quality.displayName
                // Check if voice name already includes quality descriptor
                let displayName: String
                if voice.name.lowercased().contains(qualityName.lowercased()) {
                    // Name already has quality, don't duplicate
                    displayName = voice.name
                } else {
                    // Add quality descriptor
                    displayName = "\(voice.name) (\(qualityName))"
                }
                return (voice.identifier, displayName, qualityName, voice.language)
            }

        LogManager.shared.log("🎙️ Filtered English voices: \(voices.count)", category: "AppSettings")
        for voice in voices.prefix(5) {
            LogManager.shared.log("  - \(voice.1)", category: "AppSettings")
        }

        // Cache the result
        cachedAvailableVoices = voices
        return voices
    }

    /// Get only premium quality voices (for "All Premium Voices" rotation)
    static var premiumVoices: [(identifier: String, name: String, quality: String, language: String)] {
        // Return cached value if available
        if let cached = cachedPremiumVoices {
            return cached
        }

        let allVoices = AVSpeechSynthesisVoice.speechVoices()

        let voices = allVoices
            .filter {
                let lang = $0.language.lowercased()
                return lang.hasPrefix("en-") || lang == "en"
            }
            .filter { $0.quality == .premium }
            .sorted { $0.name < $1.name }
            .map { voice in
                (voice.identifier, voice.name, "Premium", voice.language)
            }

        // Cache the result
        cachedPremiumVoices = voices
        return voices
    }

    /// Compute a stable hash for a string that remains consistent across app launches
    /// - Parameter string: The string to hash
    /// - Returns: A non-negative integer hash value
    private func stableHash(_ string: String) -> Int {
        var hash = 0
        for char in string.unicodeScalars {
            hash = hash &* 31 &+ Int(char.value)
        }
        return abs(hash)
    }

    /// Resolve the actual voice identifier to use for speech
    /// - Parameters:
    ///   - workingDirectory: Optional working directory for deterministic voice rotation
    /// - Returns: Voice identifier to use, or nil for system default
    func resolveVoiceIdentifier(forWorkingDirectory workingDirectory: String? = nil) -> String? {
        guard let selected = selectedVoiceIdentifier else {
            return nil
        }

        // If not using "All Premium Voices" mode, return the selected voice directly
        guard selected == Self.allPremiumVoicesIdentifier else {
            return selected
        }

        // Get available premium voices
        let premiumVoices = Self.premiumVoices

        // No premium voices available - fall back to first available voice or nil
        guard !premiumVoices.isEmpty else {
            return Self.availableVoices.first?.identifier
        }

        // Only one premium voice - use it
        guard premiumVoices.count > 1 else {
            return premiumVoices.first?.identifier
        }

        // Multiple premium voices - rotate based on working directory hash
        guard let workingDirectory = workingDirectory else {
            // No working directory provided - use first premium voice
            return premiumVoices.first?.identifier
        }

        // Use stable hash of working directory to select voice
        let hashValue = stableHash(workingDirectory)
        let index = hashValue % premiumVoices.count
        let selectedVoice = premiumVoices[index]
        LogManager.shared.log("🎙️ Voice rotation: project \(workingDirectory.split(separator: "/").last ?? "unknown") → \(selectedVoice.name) (index \(index) of \(premiumVoices.count))", category: "AppSettings")
        return selectedVoice.identifier
    }

    init() {
        // Load initial values BEFORE setting up publishers to avoid triggering writes on launch
        self.serverURL = UserDefaults.standard.string(forKey: "serverURL") ?? ""
        // Default empty (not "8080") so fresh installs don't silently dial a wrong port before the user configures the server.
        self.serverPort = UserDefaults.standard.string(forKey: "serverPort") ?? ""

        // On first launch, default to the first available premium voice
        if let savedVoice = UserDefaults.standard.string(forKey: "selectedVoiceIdentifier") {
            self.selectedVoiceIdentifier = savedVoice
        } else if let firstPremiumVoice = Self.availableVoices.first {
            self.selectedVoiceIdentifier = firstPremiumVoice.identifier
            UserDefaults.standard.set(firstPremiumVoice.identifier, forKey: "selectedVoiceIdentifier")
        } else {
            self.selectedVoiceIdentifier = nil
        }

        self.continuePlaybackWhenLocked = UserDefaults.standard.object(forKey: "continuePlaybackWhenLocked") as? Bool ?? true
        self.recentSessionsLimit = UserDefaults.standard.object(forKey: "recentSessionsLimit") as? Int ?? 5
        self.notifyOnResponse = UserDefaults.standard.object(forKey: "notifyOnResponse") as? Bool ?? true
        self.resourceStorageLocation = UserDefaults.standard.string(forKey: "resourceStorageLocation") ?? "~/Downloads"
        self.queueEnabled = UserDefaults.standard.object(forKey: "queueEnabled") as? Bool ?? false
        self.priorityQueueEnabled = UserDefaults.standard.object(forKey: "priorityQueueEnabled") as? Bool ?? false
        self.respectSilentMode = UserDefaults.standard.object(forKey: "respectSilentMode") as? Bool ?? true
        self.systemPrompt = UserDefaults.standard.string(forKey: "systemPrompt") ?? ""
        self.maxMessageSizeKB = UserDefaults.standard.object(forKey: "maxMessageSizeKB") as? Int ?? 200
        self.defaultProvider = UserDefaults.standard.string(forKey: "defaultProvider") ?? "claude"

        #if os(macOS)
        self.lastUsedDirectory = UserDefaults.standard.string(forKey: "lastUsedDirectory")
        self.recentDirectories = UserDefaults.standard.stringArray(forKey: "recentDirectories") ?? []
        self.drivingModeEnabled = UserDefaults.standard.bool(forKey: "drivingModeEnabled")
        self.drivingReplayCount = DrivingModeLayout.clampedReplayCount(
            UserDefaults.standard.object(forKey: "drivingReplayCount") as? Int ?? DrivingModeLayout.defaultReplayCount)
        self.drivingSessionId = UserDefaults.standard.string(forKey: "drivingSessionId").flatMap { UUID(uuidString: $0) }
        self.drivingKeepOnTop = UserDefaults.standard.object(forKey: "drivingKeepOnTop") as? Bool ?? true
        #endif
        self.headsetModeEnabled = UserDefaults.standard.bool(forKey: "headsetModeEnabled")
        self.headsetAutoSend = UserDefaults.standard.object(forKey: "headsetAutoSend") as? Bool ?? true
        // Default OFF: bool(forKey:) returns false when the key is absent.
        self.headsetAudibleCuesEnabled = UserDefaults.standard.bool(forKey: "headsetAudibleCuesEnabled")
        self.blueParrottEnabled = UserDefaults.standard.bool(forKey: "blueParrottEnabled")
        // Validate-parse the stored UUID string; nil when absent or unparseable.
        self.blueParrottPeripheralID = UserDefaults.standard.string(forKey: "blueParrottPeripheralID")
            .flatMap { UUID(uuidString: $0) }

        // Set up debounced publishers for text fields (serverURL and serverPort)
        // dropFirst() skips the initial value to avoid writing on init
        // Only save to UserDefaults after user stops typing for 0.5 seconds
        $serverURL
            .dropFirst()
            .debounce(for: .seconds(0.5), scheduler: DispatchQueue.main)
            .sink { [weak self] value in
                guard let self = self else { return }
                UserDefaults.standard.set(value, forKey: "serverURL")
                self.sharedDefaults?.set(value, forKey: "serverURL")
                // Saved half a second after the last keystroke, whether or not it is
                // then applied: the next launch connects to whatever was typed.
                LogManager.shared.log("Saved typed server address '\(value)' (0.5s after the last keystroke, not on Apply); the next launch uses it even if it is never applied", category: "AppSettings")
            }
            .store(in: &cancellables)

        $serverPort
            .dropFirst()
            .debounce(for: .seconds(0.5), scheduler: DispatchQueue.main)
            .sink { [weak self] value in
                guard let self = self else { return }
                UserDefaults.standard.set(value, forKey: "serverPort")
                self.sharedDefaults?.set(value, forKey: "serverPort")
                LogManager.shared.log("Saved typed server port '\(value)' (0.5s after the last keystroke, not on Apply); the next launch uses it even if it is never applied", category: "AppSettings")
            }
            .store(in: &cancellables)

        $systemPrompt
            .dropFirst()
            .debounce(for: .seconds(0.5), scheduler: DispatchQueue.main)
            .sink { [weak self] value in
                guard let self = self else { return }
                UserDefaults.standard.set(value, forKey: "systemPrompt")
                LogManager.shared.log("Saved typed system prompt (length=\(value.count), 0.5s after the last keystroke)", category: "AppSettings")
            }
            .store(in: &cancellables)

        // Sync settings to shared UserDefaults for share extension access
        syncToSharedDefaults()
    }

    /// Sync current settings to shared UserDefaults so share extension can access them
    private func syncToSharedDefaults() {
        sharedDefaults?.set(serverURL, forKey: "serverURL")
        sharedDefaults?.set(serverPort, forKey: "serverPort")
        sharedDefaults?.set(resourceStorageLocation, forKey: "resourceStorageLocation")
    }

    func testConnection(completion: @escaping (Bool, String) -> Void) {
        // Basic validation
        guard !serverURL.isEmpty else {
            completion(false, "Server address is required")
            return
        }

        guard !serverPort.isEmpty, let _ = Int(serverPort) else {
            completion(false, "Valid port number is required")
            return
        }

        // Attempt to connect to the WebSocket
        guard let url = URL(string: fullServerURL) else {
            completion(false, "Invalid URL format")
            return
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 5

        let task = URLSession.shared.webSocketTask(with: request)

        // Report one result only. The timeout below used to fire five seconds after
        // every test, so a "Connection successful!" (or the real error) was replaced
        // by "Connection timeout". Read and written on the main queue.
        var reported = false
        let report: (Bool, String) -> Void = { success, message in
            guard !reported else { return }
            reported = true
            completion(success, message)
        }

        task.receive { result in
            switch result {
            case .success:
                task.cancel(with: .goingAway, reason: nil)
                DispatchQueue.main.async {
                    report(true, "Connection successful!")
                }
            case .failure(let error):
                DispatchQueue.main.async {
                    report(false, "Connection failed: \(error.localizedDescription)")
                }
            }
        }

        task.resume()

        // Give up after the timeout, unless a result has already been reported.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.connectionTestTimeout) {
            guard !reported else { return }
            task.cancel(with: .goingAway, reason: nil)
            report(false, "Connection timeout")
        }
    }

    /// How long `testConnection` waits for the server before reporting a timeout.
    static let connectionTestTimeout: TimeInterval = 5
}

// MARK: - AVSpeechSynthesisVoiceQuality Extensions

extension AVSpeechSynthesisVoiceQuality {
    var displayName: String {
        switch self {
        case .default:
            return "Default"
        case .enhanced:
            return "Enhanced"
        case .premium:
            return "Premium"
        @unknown default:
            return "Unknown"
        }
    }

    var sortOrder: Int {
        switch self {
        case .premium:
            return 0
        case .enhanced:
            return 1
        case .default:
            return 2
        @unknown default:
            return 3
        }
    }
}
