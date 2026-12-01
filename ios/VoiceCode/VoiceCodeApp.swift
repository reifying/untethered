// VoiceCodeApp.swift
// Main app entry point for voice-code iOS and macOS app

import SwiftUI
import UserNotifications
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

// MARK: - Navigation Targets

enum ResourcesNavigationTarget: Hashable {
    case list
    case share
}

@main
struct VoiceCodeApp: App {
    let persistenceController = PersistenceController.shared
    @StateObject private var settings = AppSettings()
    @StateObject private var draftManager = DraftManager()
    @StateObject private var voiceOutput: VoiceOutputManager
    @StateObject private var client: VoiceCodeClient
    @StateObject private var resourcesManager: ResourcesManager
    @StateObject private var voiceInput: VoiceInputManager
    @StateObject private var headsetManager: HeadsetRemoteCommandManager
    #if os(macOS)
    @StateObject private var drivingMode: DrivingModeController
    #endif

    init() {
        #if os(macOS)
        // Before anything reads a setting: put back the settings a unit-test run
        // left changed, or (under test) remember them. See TestRunDefaultsGuard.
        TestRunDefaultsGuard.run()
        LogManager.shared.startPersisting()
        // A frozen app leaves no crash report: log when the main thread stops answering, and where.
        if !TestingEnvironment.isTestRun { MainThreadWatchdog.shared.start() }
        #endif
        // Create instances in correct dependency order
        let settings = AppSettings()
        let voiceManager = VoiceOutputManager(appSettings: settings)
        #if canImport(FluidAudio)
        // Load (or, on Wi-Fi, first download) the Kokoro voice. Apple's voice reads until it's ready.
        KokoroSpeechEngine.shared.start()
        #endif
        #if os(macOS) && canImport(FluidAudio)
        // Load the on-device recognizer if Settings chose it.
        OnDeviceSpeechRecognizer.shared.start()
        #endif
        if !TestingEnvironment.isTestRun {
            // Learn the vocabulary from the sessions when the list is old, once launch has settled.
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) {
                SpeechVocabularyStore.shared.refreshIfStale()
            }
        }
        let voiceClient = VoiceCodeClient(
            serverURL: settings.fullServerURL,
            voiceOutputManager: voiceManager,
            appSettings: settings
        )
        let resManager = ResourcesManager(voiceCodeClient: voiceClient, appSettings: settings)

        // Initialize StateObjects
        _settings = StateObject(wrappedValue: settings)
        _draftManager = StateObject(wrappedValue: DraftManager())
        _voiceOutput = StateObject(wrappedValue: voiceManager)
        _client = StateObject(wrappedValue: voiceClient)
        _resourcesManager = StateObject(wrappedValue: resManager)
        let sharedVoiceInput = VoiceInputManager(voiceOutputManager: voiceManager)
        _voiceInput = StateObject(wrappedValue: sharedVoiceInput)
        let headset = HeadsetRemoteCommandManager(
            voiceInput: sharedVoiceInput,
            voiceOutput: voiceManager,
            client: voiceClient,
            settings: settings
        )
        _headsetManager = StateObject(wrappedValue: headset)
        #if os(macOS)
        // Registered here, once the headset manager exists, so its last line (the
        // system output left moved off the headset) is written before the
        // clean-exit marker.
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                               object: nil, queue: .main) { _ in
            headset.logOutputRouteAtQuit()
            LogManager.shared.markCleanExit()
        }
        _drivingMode = StateObject(wrappedValue: DrivingModeController(
            settings: settings,
            client: voiceClient,
            voiceOutput: voiceManager,
            voiceInput: sharedVoiceInput,
            headset: headset
        ))
        #endif
    }

    var body: some Scene {
        WindowGroup(id: Self.mainWindowID) {
            rootView
            .environment(\.managedObjectContext, persistenceController.container.viewContext)
            .environmentObject(draftManager)
            // Injected on BOTH platforms: macOS ConversationView / ConversationVoiceInputView
            // now consume headsetManager via @EnvironmentObject (mic button shares the
            // session reducer). Without this the macOS window tree lacks it and rendering a
            // selected session traps with "No ObservableObject of type … found".
            .environmentObject(headsetManager)
            #if os(macOS)
            .environmentObject(drivingMode)
            // A voicecode:// link goes to the window that is already open. Without
            // this, WindowGroup opens another window for every link.
            .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
            #endif
        }
        #if os(macOS)
        .commands {
            CommandMenu("Driving") {
                // With no session named, driving mode takes the conversation on
                // screen, else the one it drove last, else the most recent.
                Button(drivingMode.isActive ? "Exit Driving Mode" : "Enter Driving Mode") {
                    drivingMode.toggle()
                }
                .keyboardShortcut("d", modifiers: [.command, .shift])

                Divider()

                Button("Repeat Last Reply") {
                    headsetManager.repeatLastReplyFromUI()
                }
                .keyboardShortcut("r", modifiers: [.command, .option])
            }

            // Edit menu additions
            CommandGroup(after: .textEditing) {
                Button("Stop Speaking") {
                    voiceOutput.stop()
                }
                .keyboardShortcut(".", modifiers: [.command])
                .disabled(!voiceOutput.isSpeaking)

                Button(voiceOutput.isMuted ? "Unmute Voice" : "Mute Voice") {
                    voiceOutput.isMuted.toggle()
                }
                .keyboardShortcut("m", modifiers: [.command, .shift])

                Divider()

                Button("Command Palette") {
                    // ⌘K is also on the conversation toolbar's Cancel Prompt button.
                    // Whichever of the two lines appears after a ⌘K is the one that won.
                    LogManager.shared.log("Menu: Command Palette fired (⌘K or the menu item)", category: "Menu")
                    NotificationCenter.default.post(name: .showCommandPalette, object: nil)
                }
                .keyboardShortcut("k", modifiers: [.command])

                Divider()

                Button("Reclaim Headset") {
                    headsetManager.reclaimNowPlaying()
                }
                .keyboardShortcut("h", modifiers: [.command, .shift])
            }

            // View menu additions
            CommandGroup(after: .toolbar) {
                Button("Toggle Sidebar") {
                    NotificationCenter.default.post(name: .toggleSidebar, object: nil)
                }
                .keyboardShortcut("0", modifiers: [.command])

                Button("Focus Sidebar") {
                    NotificationCenter.default.post(name: .focusSidebar, object: nil)
                }
                .keyboardShortcut("1", modifiers: [.command])

                Button("Focus Conversation") {
                    NotificationCenter.default.post(name: .focusConversation, object: nil)
                }
                .keyboardShortcut("2", modifiers: [.command])
            }

            // Session menu
            CommandMenu("Session") {
                Button("New Session") {
                    // ⌘N is also File ▸ New Window. If ⌘N opens a window instead, this
                    // line is absent and "RootView appeared" shows a second window.
                    LogManager.shared.log("Menu: Session ▸ New Session fired (⌘N or the menu item)", category: "Menu")
                    NotificationCenter.default.post(name: .createNewSession, object: nil)
                }
                .keyboardShortcut("n", modifiers: [.command])

                Button("Refresh Session") {
                    NotificationCenter.default.post(name: .refreshSession, object: nil)
                }
                .keyboardShortcut("r", modifiers: [.command])

                Button("Compact Session") {
                    NotificationCenter.default.post(name: .compactSession, object: nil)
                }
                .keyboardShortcut("c", modifiers: [.command, .shift])

                Button("Session Info") {
                    NotificationCenter.default.post(name: .showSessionInfo, object: nil)
                }
                .keyboardShortcut("i", modifiers: [.command])

                Divider()

                Button("Previous Session") {
                    NotificationCenter.default.post(name: .selectPreviousSession, object: nil)
                }
                .keyboardShortcut("[", modifiers: [.command])

                Button("Next Session") {
                    NotificationCenter.default.post(name: .selectNextSession, object: nil)
                }
                .keyboardShortcut("]", modifiers: [.command])
            }
        }
        #endif

        #if os(macOS)
        // "View Full" on a message opens it here, one window per message.
        WindowGroup("Full Message", id: FullMessageWindow.id, for: FullMessageWindowValue.self) { $value in
            if let value {
                FullMessageWindowContent(value: value)
                    .environment(\.managedObjectContext, persistenceController.container.viewContext)
                    .environmentObject(client)
                    .environmentObject(voiceOutput)
            }
        }
        .defaultSize(FullMessageWindow.defaultSize)
        // A message window is a quick look, not part of the workspace: don't bring them
        // all back at the next launch, and don't add a File > New item for them.
        .restorationBehavior(.disabled)
        .commandsRemoved()

        Settings {
            MacSettingsView()
                .environmentObject(settings)
                .environmentObject(client)
                .environmentObject(voiceOutput)
                .environmentObject(headsetManager)
                .environmentObject(drivingMode)
        }

        VoiceCodeMenuBarExtra(
            client: client,
            settings: settings,
            voiceOutput: voiceOutput,
            voiceInput: voiceInput
        )
        #endif
    }

    /// Named so the menu bar's "Open VoiceCode" can open a window when none is left.
    static var mainWindowID: String {
        #if os(macOS)
        MenuBarHelpers.mainWindowID
        #else
        "main"
        #endif
    }

    private var rootView: RootView {
        #if os(macOS)
        RootView(
            settings: settings,
            voiceOutput: voiceOutput,
            client: client,
            resourcesManager: resourcesManager,
            voiceInput: voiceInput,
            drivingMode: drivingMode
        )
        #else
        RootView(
            settings: settings,
            voiceOutput: voiceOutput,
            client: client,
            resourcesManager: resourcesManager,
            voiceInput: voiceInput
        )
        #endif
    }
}

// MARK: - Root View

struct RootView: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var voiceOutput: VoiceOutputManager
    @ObservedObject var client: VoiceCodeClient
    @ObservedObject var resourcesManager: ResourcesManager
    @ObservedObject var voiceInput: VoiceInputManager
    #if os(iOS)
    @EnvironmentObject private var headsetManager: HeadsetRemoteCommandManager
    #else
    @ObservedObject var drivingMode: DrivingModeController
    #endif
    @State private var showingSettings = false
    @State private var navigationPath = NavigationPath()
    @State private var recentSessions: [RecentSession] = []
    @Environment(\.managedObjectContext) private var viewContext

    #if os(macOS)
    @State private var selectedSessionId: UUID?
    @State private var sidebarVisibility: NavigationSplitViewVisibility = .all
    @State private var showCommandPalette = false
    @State private var sessions: [CDBackendSession] = []
    #endif

    var body: some View {
        navigationContent
            .onAppear {
                LogManager.shared.log("🔵 RootView appeared, setting up recent sessions callback", category: "RootView")
                #if os(macOS)
                let mainWindows = NSApplication.shared.windows.filter(MenuBarHelpers.isMainAppWindow).count
                if mainWindows > 1 {
                    LogManager.shared.log("⚠️ RootView appeared in a second main window (\(mainWindows) open; File ▸ New Window or ⌘N). The windows share one connection, and this window now takes over the recent-sessions callback from the other", category: "RootView")
                }
                #endif

                // Set up NotificationManager with VoiceOutputManager
                NotificationManager.shared.setVoiceOutputManager(voiceOutput)

                // Request notification permissions
                Task {
                    let authorized = await NotificationManager.shared.requestAuthorization()
                    if authorized {
                        LogManager.shared.log("✅ Notifications enabled for 'Read Aloud' feature", category: "RootView")
                    }
                }

                // Pre-load voices asynchronously to avoid Settings view hangs
                AppSettings.preloadVoices()

                // Set up callback for recent_sessions before connecting
                client.onRecentSessionsReceived = { sessions in
                    LogManager.shared.log("📥 Received \(sessions.count) recent sessions from backend", category: "RootView")

                    // Debug: log first session JSON keys
                    if let firstSession = sessions.first {
                        LogManager.shared.log("🔍 First session keys: \(firstSession.keys.sorted())", category: "RootView")
                        LogManager.shared.log("🔍 First session JSON: \(firstSession)", category: "RootView")
                    }

                    // Backend provides session names directly - no CoreData lookup needed
                    let parsed = RecentSession.parseRecentSessions(sessions)
                    LogManager.shared.log("✅ Successfully parsed \(parsed.count) of \(sessions.count) sessions from backend", category: "RootView")

                    // Defer state update to avoid SwiftUI update conflicts
                    DispatchQueue.main.async {
                        self.recentSessions = parsed
                        LogManager.shared.log("🔄 Updated recentSessions state array, count: \(self.recentSessions.count)", category: "RootView")
                    }
                }
                LogManager.shared.log("🔌 Connecting to backend...", category: "RootView")
                client.connect()

                // Process pending uploads after connection
                LogManager.shared.log("📂 Checking for pending resource uploads...", category: "RootView")
                resourcesManager.updatePendingCount()

                #if os(macOS)
                // The app was in driving mode when it last ran (it crashed, or was
                // quit mid-drive): come back in it, on the same session.
                if settings.drivingModeEnabled, !drivingMode.isActive, !TestingEnvironment.isTestRun {
                    LogManager.shared.log("🚗 Driving mode was on at last exit, resuming it", category: "RootView")
                    drivingMode.enter()
                }
                #endif
            }
            #if os(iOS)
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
                LogManager.shared.log("🔄 App entering foreground, checking for pending uploads...", category: "RootView")
                resourcesManager.updatePendingCount()
                if client.isConnected {
                    resourcesManager.processPendingUploads()
                }
                headsetManager.reclaimNowPlaying()
            }
            #elseif os(macOS)
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                LogManager.shared.log("🔄 App became active, checking for pending uploads...", category: "RootView")
                resourcesManager.updatePendingCount()
                if client.isConnected {
                    resourcesManager.processPendingUploads()
                }
            }
            // Here, not on the split view, so links work in driving mode too.
            .onOpenURL { url in
                handleDeepLink(url)
            }
            #endif
    }

    // MARK: - Platform Navigation Content

    @ViewBuilder
    private var navigationContent: some View {
        #if os(macOS)
        // Driving mode replaces the whole window. The sidebar and conversation are
        // not just covered, they are not built: nothing in them renders, lays out
        // or sizes the window for the length of a drive.
        if drivingMode.isActive {
            DrivingModeView(controller: drivingMode, client: client, settings: settings, voiceInput: voiceInput)
        } else {
            macSplitView
        }
        #else
        iosNavigationStack
        #endif
    }

    #if os(macOS)
    private var macSplitView: some View {
        NavigationSplitView(columnVisibility: $sidebarVisibility) {
            SessionSidebarView(
                client: client,
                settings: settings,
                selectedSessionId: $selectedSessionId,
                recentSessions: $recentSessions
            )
            .navigationSplitViewColumnWidth(min: 200, ideal: 250, max: 350)
        } detail: {
            if let sessionId = selectedSessionId {
                SessionLookupView(
                    sessionId: sessionId,
                    client: client,
                    voiceOutput: voiceOutput,
                    settings: settings,
                    sharedVoiceInput: voiceInput
                )
            } else {
                EmptyDetailView()
            }
        }
        .navigationSplitViewStyle(.balanced)
        .overlay {
            if showCommandPalette {
                CommandPaletteOverlay(
                    client: client,
                    voiceOutput: voiceOutput,
                    isPresented: $showCommandPalette,
                    onAction: { action in
                        handleCommandPaletteAction(action)
                    }
                )
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .showCommandPalette)) { _ in
            showCommandPalette.toggle()
        }
        .onReceive(NotificationCenter.default.publisher(for: .toggleSidebar)) { _ in
            withAnimation {
                sidebarVisibility = sidebarVisibility == .all ? .detailOnly : .all
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .focusSidebar)) { _ in
            LogManager.shared.log("Focus Sidebar (⌘1): sidebar shown (was \(sidebarVisibility == .all ? "visible" : "hidden")); keyboard focus is NOT moved, that part is not implemented", category: "RootView")
            withAnimation {
                sidebarVisibility = .all
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .focusConversation)) { _ in
            // Keep sidebar visible but focus is conceptual; no-op beyond ensuring detail is visible
            LogManager.shared.log("Focus Conversation (⌘2): received and ignored, it does nothing (selected session=\(selectedSessionId?.uuidString.lowercased() ?? "none"))", category: "RootView")
        }
        .onReceive(NotificationCenter.default.publisher(for: .createNewSession)) { _ in
            NotificationCenter.default.post(name: .sidebarCreateNewSession, object: nil)
        }
        .onReceive(NotificationCenter.default.publisher(for: .selectPreviousSession)) { _ in
            selectAdjacentSession(direction: -1)
        }
        .onReceive(NotificationCenter.default.publisher(for: .selectNextSession)) { _ in
            selectAdjacentSession(direction: 1)
        }
        .task {
            loadSessionsForNavigation()
        }
        .onReceive(NotificationCenter.default.publisher(for: .sessionListDidUpdate)) { _ in
            loadSessionsForNavigation()
        }
        .onAppear {
            // Back from driving mode: show the session that was being driven.
            if selectedSessionId == nil, let driven = drivingMode.sessionId {
                selectedSessionId = driven
            }
        }
    }
    #else
    private var iosNavigationStack: some View {
        NavigationStack(path: $navigationPath) {
            DirectoryListView(client: client, settings: settings, voiceOutput: voiceOutput, showingSettings: $showingSettings, recentSessions: $recentSessions, navigationPath: $navigationPath, resourcesManager: resourcesManager)
                .navigationDestination(for: String.self) { workingDirectory in
                    SessionsForDirectoryView(
                        workingDirectory: workingDirectory,
                        client: client,
                        settings: settings,
                        voiceOutput: voiceOutput,
                        showingSettings: $showingSettings,
                        navigationPath: $navigationPath
                    )
                }
                .navigationDestination(for: UUID.self) { sessionId in
                    SessionLookupView(
                        sessionId: sessionId,
                        client: client,
                        voiceOutput: voiceOutput,
                        settings: settings,
                        sharedVoiceInput: voiceInput
                    )
                }
                .navigationDestination(for: ResourcesNavigationTarget.self) { target in
                    switch target {
                    case .list:
                        ResourcesView(resourcesManager: resourcesManager, client: client)
                    case .share:
                        ResourceShareView(resourcesManager: resourcesManager)
                    }
                }
        }
        .sheet(isPresented: $showingSettings) {
            settingsView
        }
    }
    #endif

    // MARK: - Shared Settings View

    private var settingsView: some View {
        SettingsView(
            settings: settings,
            onServerChange: { newURL in
                client.updateServerURL(newURL)
            },
            onMaxMessageSizeChange: { sizeKB in
                client.sendMaxMessageSize(sizeKB)
            },
            voiceOutputManager: voiceOutput,
            onAPIKeyChanged: {
                // Reconnect with new key
                client.disconnect()
                client.connect()
            }
        )
    }

    // MARK: - macOS Session Navigation

    #if os(macOS)
    private func loadSessionsForNavigation() {
        do {
            sessions = try CDBackendSession.fetchActiveSessions(context: viewContext)
        } catch {
            LogManager.shared.log("Failed to load sessions for navigation: \(error)", category: "RootView")
        }
    }

    private func selectAdjacentSession(direction: Int) {
        let sortedSessions = sessions.sorted { $0.lastModified > $1.lastModified }
        guard !sortedSessions.isEmpty else { return }

        if let currentId = selectedSessionId,
           let currentIndex = sortedSessions.firstIndex(where: { $0.id == currentId }) {
            let newIndex = currentIndex + direction
            if newIndex >= 0 && newIndex < sortedSessions.count {
                selectedSessionId = sortedSessions[newIndex].id
            }
        } else {
            // No session selected, select first
            selectedSessionId = sortedSessions.first?.id
        }
    }

    private func handleDeepLink(_ url: URL) {
        guard let deepLink = DeepLinkURL.parse(url) else { return }

        switch deepLink {
        case .driving(let on):
            LogManager.shared.log("Deep link: driving mode \(on ? "on" : "off")", category: "RootView")
            if on {
                drivingMode.enter(preferred: selectedSessionId)
            } else {
                drivingMode.exit()
            }
        case .session(let sessionId):
            LogManager.shared.log("Deep link: navigating to session \(sessionId.uuidString.lowercased())", category: "RootView")
            do {
                // First try direct UUID match (CDBackendSession.id)
                let request = CDBackendSession.fetchBackendSession(id: sessionId)
                if let session = try viewContext.fetch(request).first {
                    openSessionFromDeepLink(session.id)
                    return
                }
                // Fall back to matching by backendName (Claude session ID as string)
                let nameRequest = CDBackendSession.fetchBackendSession(backendName: sessionId.uuidString.lowercased())
                if let match = try viewContext.fetch(nameRequest).first {
                    openSessionFromDeepLink(match.id)
                    return
                }
                LogManager.shared.log("Deep link: session \(sessionId) not found in CoreData", category: "RootView")
            } catch {
                LogManager.shared.log("Deep link: CoreData fetch failed for session \(sessionId): \(error.localizedDescription)", category: "RootView")
            }
        }
    }

    /// Show a session a link named. In driving mode the link changes which session
    /// is being driven, and the driving screen stays up.
    private func openSessionFromDeepLink(_ sessionId: UUID) {
        selectedSessionId = sessionId
        if drivingMode.isActive {
            drivingMode.enter(preferred: sessionId)
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func handleCommandPaletteAction(_ action: CommandPaletteAction) {
        switch action {
        case .newSession:
            NotificationCenter.default.post(name: .sidebarCreateNewSession, object: nil)
        case .refreshSession:
            NotificationCenter.default.post(name: .refreshSession, object: nil)
        case .compactSession:
            NotificationCenter.default.post(name: .compactSession, object: nil)
        case .sessionInfo:
            NotificationCenter.default.post(name: .showSessionInfo, object: nil)
        case .stopSpeaking:
            voiceOutput.stop()
        case .toggleMute:
            voiceOutput.isMuted.toggle()
        case .toggleSidebar:
            withAnimation {
                sidebarVisibility = sidebarVisibility == .all ? .detailOnly : .all
            }
        case .runCommand(let commandId):
            LogManager.shared.log("⚠️ Command palette: run command '\(commandId)' posted .executeCommand, which nothing observes: the command does NOT run (connected=\(client.isConnected), selected session=\(selectedSessionId?.uuidString.lowercased() ?? "none"))", category: "RootView")
            NotificationCenter.default.post(name: .executeCommand, object: commandId)
        }
    }
    #endif
}

// MARK: - Deep Link URL Parsing

/// Parses voicecode:// deep link URLs into navigation actions.
/// Supports: voicecode://session/{uuid}, voicecode://driving/on, voicecode://driving/off
enum DeepLinkURL: Equatable {
    case session(UUID)
    /// Turn the Mac app's driving mode on or off, so it can be done without touching
    /// the laptop (by an agent, a shortcut or a script).
    case driving(Bool)

    /// Parse a voicecode:// URL into a DeepLinkURL action.
    /// Returns nil if the URL is not a valid voicecode deep link.
    static func parse(_ url: URL) -> DeepLinkURL? {
        guard url.scheme == "voicecode" else {
            LogManager.shared.log("Deep link ignored: unexpected scheme '\(url.scheme ?? "nil")' in URL: \(url)", category: "RootView")
            return nil
        }
        if url.host == "driving" {
            switch url.lastPathComponent.lowercased() {
            case "on": return .driving(true)
            case "off": return .driving(false)
            default:
                LogManager.shared.log("Deep link ignored: expected driving/on or driving/off in URL: \(url)", category: "RootView")
                return nil
            }
        }
        guard url.host == "session" else {
            LogManager.shared.log("Deep link ignored: unknown host '\(url.host ?? "nil")' in URL: \(url)", category: "RootView")
            return nil
        }
        let pathComponent = url.lastPathComponent
        guard !pathComponent.isEmpty, pathComponent != "/" else {
            LogManager.shared.log("Deep link ignored: missing session ID in URL: \(url)", category: "RootView")
            return nil
        }
        guard let uuid = UUID(uuidString: pathComponent) else {
            LogManager.shared.log("Deep link ignored: invalid UUID '\(pathComponent)' in URL: \(url)", category: "RootView")
            return nil
        }
        return .session(uuid)
    }
}

// MARK: - Command Notifications

#if os(macOS)
extension Notification.Name {
    static let showCommandPalette = Notification.Name("showCommandPalette")
    static let toggleSidebar = Notification.Name("toggleSidebar")
    static let focusSidebar = Notification.Name("focusSidebar")
    static let focusConversation = Notification.Name("focusConversation")
    static let createNewSession = Notification.Name("createNewSession")
    static let sidebarCreateNewSession = Notification.Name("sidebarCreateNewSession")
    static let refreshSession = Notification.Name("refreshSession")
    static let compactSession = Notification.Name("compactSessionCommand")
    static let showSessionInfo = Notification.Name("showSessionInfo")
    static let selectPreviousSession = Notification.Name("selectPreviousSession")
    static let selectNextSession = Notification.Name("selectNextSession")
    static let executeCommand = Notification.Name("executeCommand")
}
#endif
