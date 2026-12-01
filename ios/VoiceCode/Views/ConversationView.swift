// ConversationView.swift
// Displays conversation for a selected CoreData session with lazy loading

import SwiftUI
import CoreData
import Combine
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

// Render loop detector - tracks renders per second
private class RenderLoopDetector {
    static let shared = RenderLoopDetector()
    private var renderCount = 0
    private var windowStart = Date()
    private let windowSize: TimeInterval = 1.0  // 1 second window
    private let threshold = 50  // More than 50 renders/sec is suspicious

    func recordRender() {
        let now = Date()
        if now.timeIntervalSince(windowStart) > windowSize {
            // Check if we exceeded threshold in the last window
            if renderCount > threshold {
                LogManager.shared.log("🚨 RENDER LOOP DETECTED: \(self.renderCount) renders in 1 second!", category: "ConversationView")
            }
            // Reset window
            renderCount = 1
            windowStart = now
        } else {
            renderCount += 1
            // Log warning at multiples of threshold while in same window
            if renderCount == threshold || renderCount == threshold * 2 {
                LogManager.shared.log("⚠️ High render rate: \(self.renderCount) renders in <1s", category: "ConversationView")
            }
        }
    }
}

struct ConversationView: View {
    @ObservedObject var session: CDBackendSession
    @ObservedObject var client: VoiceCodeClient
    @StateObject var voiceOutput: VoiceOutputManager
    #if os(macOS)
    @ObservedObject var voiceInput: VoiceInputManager
    #else
    @StateObject var voiceInput: VoiceInputManager
    #endif
    @ObservedObject var settings: AppSettings
    @Environment(\.managedObjectContext) private var viewContext
    @Environment(\.scenePhase) private var scenePhase
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif
    @EnvironmentObject var draftManager: DraftManager
    #if os(macOS)
    // macOS: the on-screen mic button shares the headset's session reducer; this view
    // injects its rich send (`sendPromptText`) so the reducer's finalize sends through
    // one path. See `wireVoiceSend()`.
    @EnvironmentObject private var headsetManager: HeadsetRemoteCommandManager
    @EnvironmentObject private var drivingMode: DrivingModeController
    #endif

    @State private var isLoading = false
    @State private var hasSubscribedThisAppear = false  // Tracks if we've already subscribed this onAppear cycle
    @State private var promptText = ""
    @State private var isVoiceMode = true
    @State private var showingRenameSheet = false
    @State private var newSessionName = ""
    @State private var showingCopyConfirmation = false
    @State private var copyConfirmationMessage = "Conversation copied to clipboard"
    @State private var showingCompactConfirmation = false
    @State private var showingAlreadyCompactedAlert = false
    @State private var isCompacting = false
    @State private var compactSuccessMessage: String?
    @State private var showingKillConfirmation = false
    @State private var showingSessionInfo = false
    @State private var showingRecipeMenu = false
    @State private var isRefreshingMessages = false

    // "View Full" sheet presentation. Lives here (above the List) rather than on
    // CDMessageView so list cell recycling and pruning can't dismiss the open sheet.
    @State private var fullMessageSnapshot: MessageSnapshot?

    // Share-logs-with-agent state
    @State private var isSharingLogs = false
    @State private var pendingLogFilename: String?  // non-nil while waiting for the upload response

    // Compaction feedback state
    @State private var wasRecentlyCompacted: Bool = false
    @State private var compactionTimestamps: [UUID: Date] = [:]

    // Provider selection for new sessions
    @State private var selectedProvider: String = "claude"

    // Ghost prompt mode (tmux-untethered-5hw): when on, the composer input is a
    // *task description*; the backend forks the session to author the real
    // prompt P and injects it. Resumed Claude sessions only.
    @State private var ghostMode: Bool = false

    // Auto-scroll state
    @State private var autoScrollEnabled = true  // Auto-scroll on by default
    @State private var scrollProxy: ScrollViewProxy?
    // Bumped on every scheduled debounced scroll. The debounced closure captures
    // the value at schedule time and only fires if it still matches at fire time,
    // so during launch count churn (20 -> 265 -> 20 -> 331 -> 22) the queued stale
    // scrolls are coalesced and only the latest generation lands.
    @State private var scrollGeneration = 0

    // Fetch messages for this session
    @FetchRequest private var messages: FetchedResults<CDMessage>

    init(session: CDBackendSession, client: VoiceCodeClient, voiceOutput: VoiceOutputManager = VoiceOutputManager(), voiceInput: VoiceInputManager, settings: AppSettings) {
        _session = ObservedObject(wrappedValue: session)
        self.client = client
        _voiceOutput = StateObject(wrappedValue: voiceOutput)
        #if os(macOS)
        _voiceInput = ObservedObject(wrappedValue: voiceInput)
        #else
        _voiceInput = StateObject(wrappedValue: voiceInput)
        #endif
        self.settings = settings

        // Setup fetch request for this session's messages
        // Note: animation: nil prevents SwiftUI from triggering animated transitions
        // for every CoreData change, reducing render cycles significantly
        _messages = FetchRequest(
            fetchRequest: CDMessage.fetchMessages(sessionId: session.id),
            animation: nil
        )
    }

    // Active recipe for this session
    private var activeRecipe: ActiveRecipe? {
        client.activeRecipes[session.id.uuidString.lowercased()]
    }

    /// Whether ghost prompts may be offered for this session. Ghost requires a
    /// resumed session (the fork copies existing context) and the Claude
    /// provider (`--fork-session` is Claude-only). See ghost-prompt design §3.3.
    private var canGhost: Bool {
        session.messageCount > 0 && session.provider == "claude"
    }

    // Stable function reference for infer name - prevents closure recreation on each render
    private func handleInferName(_ messageText: String) {
        client.requestInferredName(sessionId: session.id.uuidString.lowercased(), messageText: messageText)
    }

    /// Pruned-gap alert for this session, if any. Driven by the
    /// `SessionSyncDelegate.didDetectPrunedGap` hook in VoiceCodeClient.
    private var prunedGap: SessionHistoryPayload.Gap? {
        client.prunedGaps[session.id.uuidString.lowercased()]
    }

    /// Stalled chain cursor for this session, if any. Set when SessionSyncManager
    /// aborts an `is_complete:false` (v0.4.0) or `end_of_file:false` (v0.5.0)
    /// chain because the server's cursor is not advancing — typically a single
    /// message whose JSON encoding exceeds the per-window byte budget.
    private var stalledChainCursor: Int64? {
        client.stalledChains[session.id.uuidString.lowercased()]
    }

    var body: some View {
        let _ = RenderTracker.count(Self.self)
        let _ = RenderLoopDetector.shared.recordRender()
        VStack(spacing: 0) {
            // Pruned-gap warning — local state is partial. User-driven
            // (no automatic reload); they may keep browsing or compact/reload.
            if let gap = prunedGap {
                PrunedGapBanner(gap: gap) {
                    client.dismissPrunedGap(sessionId: session.id.uuidString.lowercased())
                }
            }

            // Stalled chain warning — history loading stopped because the server
            // could not advance past a single oversized message. Older history
            // above the cursor is unavailable in this session.
            if let cursor = stalledChainCursor {
                StalledChainBanner(cursor: cursor) {
                    client.dismissStalledChain(sessionId: session.id.uuidString.lowercased())
                }
            }

            // Messages area
            ZStack(alignment: .bottomTrailing) {
                if isLoading {
                    VStack(spacing: 16) {
                        ProgressView()
                        Text("Loading conversation...")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.top, 100)
                } else if messages.isEmpty && hasSubscribedThisAppear {
                    VStack(spacing: 16) {
                        Image(systemName: "message")
                            .font(.system(size: 64))
                            .foregroundColor(.secondary)
                        Text("No messages yet")
                            .font(.title2)
                            .foregroundColor(.secondary)
                        Text("Start a conversation to see messages here.")
                            .font(.body)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 100)
                } else if scenePhase == .active {
                    // Use List instead of LazyVStack for native cell reuse and 10x better performance
                    // List uses UICollectionView (iOS 16+) with proper view recycling
                    ScrollViewReader { proxy in
                        List {
                            ForEach(messages) { message in
                                CDMessageView(
                                    message: message,
                                    voiceOutput: voiceOutput,
                                    onInferName: handleInferName,
                                    onViewFull: { snapshot in
                                        #if os(macOS)
                                        // Its own window (see FullMessageWindow), not a sheet.
                                        openWindow(id: FullMessageWindow.id,
                                                   value: FullMessageWindowValue(snapshot: snapshot))
                                        #else
                                        fullMessageSnapshot = snapshot
                                        #endif
                                    }
                                )
                                .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                                .listRowSeparator(.hidden)
                            }

                            // Always-present, zero-height bottom anchor. Never removed,
                            // so its index path is always valid — scrolling to it can
                            // never raise (unlike a prunable messages.last?.id).
                            Color.clear
                                .frame(height: 0)
                                .id(Self.bottomAnchorID)
                                .listRowInsets(EdgeInsets())
                                .listRowSeparator(.hidden)
                        }
                        .listStyle(.plain)
                        .scrollContentBackground(.hidden)
                        // A different session gets a new List, and so the landing
                        // scroll below. macOS reuses this view across sidebar
                        // switches, which would otherwise keep the old offset.
                        .id(session.id)
                        .onAppear {
                            scrollProxy = proxy
                            // Every List built here opens on the latest message.
                            // A List is built on first open and on re-entry, but
                            // also each time it returns from the spinner, the empty
                            // state or the scenePhase placeholder (backgrounding,
                            // Control Center, the app switcher), and a new List
                            // starts at the top, so this runs every time, with no
                            // once-per-appear flag. It is deferred because in
                            // onAppear the rows are not laid out yet and the scroll
                            // does not land (.defaultScrollAnchor(.bottom) had no
                            // effect on this List either). While the user stays,
                            // only the gated auto-scroll below moves the list, so
                            // a deliberate scroll-up survives.
                            DispatchQueue.main.async {
                                LogManager.shared.log("📨 New list for session, scrolling to bottom anchor", category: "ConversationView")
                                proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
                            }
                        }
                        .onChange(of: messages.count) { oldCount, newCount in
                            // Hide loading indicator when messages arrive
                            if isLoading && newCount > 0 {
                                LogManager.shared.log("⏱️ Messages arrived (\(newCount)), hiding loading indicator", category: "ConversationView")
                                isLoading = false
                            }

                            // Show spinner instead of "No messages yet" when a file_replaced purge
                            // empties the local cache while we are subscribed. Without this the
                            // ~300 ms gap before the auto-resubscribe delivers fresh messages shows
                            // "No messages yet". The timeout fallback clears isLoading if the
                            // resubscribe never arrives (mirrors loadSessionIfNeeded's timeout, which
                            // was already scheduled before this isLoading=true transition happened).
                            if !isLoading && newCount == 0 && oldCount > 0 && hasSubscribedThisAppear {
                                LogManager.shared.log("⏱️ Messages purged (\(oldCount) → 0) while subscribed, showing loading indicator", category: "ConversationView")
                                isLoading = true
                                DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) {
                                    if self.isLoading {
                                        LogManager.shared.log("⏱️ Purge-recovery loading indicator hidden (5s timeout fallback)", category: "ConversationView")
                                        self.isLoading = false
                                    }
                                }
                            }

                            // Auto-scroll to new messages. Schedule-time gate: only on
                            // growth, with auto-scroll enabled and the View Full sheet
                            // closed (so the background list does not move away from what
                            // the user is reading).
                            guard AutoScrollDecision.shouldAutoScroll(
                                    oldCount: oldCount,
                                    newCount: newCount,
                                    autoScrollEnabled: autoScrollEnabled,
                                    isSheetOpen: fullMessageSnapshot != nil) else {
                                return
                            }
                            scheduleAutoScroll(proxy, reason: "count \(oldCount) -> \(newCount)")
                        }
                        // The count alone misses new messages. Only the newest
                        // maxMessagesPerSession are kept, so a save that adds a
                        // message often prunes older ones too, and the count then
                        // stays the same or falls. A different newest message is
                        // what "something new arrived" means.
                        .onChange(of: messages.last?.id) { oldLast, newLast in
                            guard AutoScrollDecision.shouldAutoScroll(
                                    oldLastID: oldLast,
                                    newLastID: newLast,
                                    autoScrollEnabled: autoScrollEnabled,
                                    isSheetOpen: fullMessageSnapshot != nil) else {
                                return
                            }
                            scheduleAutoScroll(proxy, reason: "newest message changed")
                        }
                    }
                } else {
                    // Show placeholder when backgrounded to prevent layout loops
                    Color.clear
                }
            }

            Divider()
            
            // Input area
            VStack(spacing: 12) {
                // Provider picker for new sessions (shown only before first prompt)
                // Use messageCount == 0 to detect new sessions (backendName is always set on creation)
                if session.messageCount == 0 {
                    Picker("Provider", selection: $selectedProvider) {
                        Text("Claude").tag("claude")
                        Text("Copilot").tag("copilot")
                        Text("Cursor").tag("cursor")
                        Text("OpenCode").tag("opencode")
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal)
                }

                // Ghost prompt toggle — resumed Claude sessions only. When on,
                // the input is a task description; the backend forks the session
                // to author the effective prompt and injects it.
                if canGhost {
                    GhostModeToggle(isOn: $ghostMode)
                        .padding(.horizontal)
                }

                // Mode toggle and connection status
                HStack {
                    Button(action: { isVoiceMode.toggle() }) {
                        HStack {
                            Image(systemName: isVoiceMode ? "mic.fill" : "keyboard")
                            Text(isVoiceMode ? "Voice Mode" : "Text Mode")
                        }
                        .font(.caption)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.blue.opacity(0.1))
                        .cornerRadius(8)
                    }
                    #if os(macOS)
                    .help(isVoiceMode ? "Switch to text input" : "Switch to voice input")
                    #endif

                    Spacer()

                    Button(action: {
                        client.forceReconnect()
                    }) {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(client.isConnected ? Color.green : Color.red)
                                .frame(width: 8, height: 8)
                            Text(client.isConnected ? "Connected" : "Disconnected")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                    #if os(macOS)
                    .help("Click to reconnect")
                    #endif
                }
                .padding(.horizontal)
                
                // Voice mode
                if isVoiceMode {
                    ConversationVoiceInputView(
                        voiceInput: voiceInput,
                        onTranscriptionComplete: { text in
                            sendPromptText(text)
                        }
                    )
                } else {
                    // Text mode
                    ConversationTextInputView(
                        text: $promptText,
                        placeholder: (ghostMode && canGhost)
                            ? "Describe a task for the agent…"
                            : "Type your message...",
                        onSend: {
                            sendPromptText(promptText)
                            promptText = ""
                        }
                    )
                }
                
                // Error display. Bounded, like the transcript in
                // ConversationVoiceInputView: an error of any length takes three
                // lines of the input area, not as many as it has.
                if let error = client.currentError {
                    Text(error)
                        .font(.caption)
                        .foregroundColor(.red)
                        .lineLimit(3)
                        .truncationMode(.tail)
                        .padding(.horizontal)
                        .padding(.vertical, 8)
                        .background(Color.red.opacity(0.1))
                        .cornerRadius(8)
                        .onTapGesture {
                            copyErrorToClipboard(error)
                        }
                }
            }
            .padding(.vertical, 12)
            .background(Color.systemBackground)
        }
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            #if os(iOS)
            ToolbarItem(placement: .navigationBarTrailing) {
                HStack(spacing: 16) {
                    Button(action: {
                        showingKillConfirmation = true
                    }) {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(.red)
                    }

                    // Recipe button - shows active recipe or opens menu
                    if let active = activeRecipe {
                        // Show active recipe with exit option
                        Menu {
                            Text("\(active.recipeLabel) - Step \(active.stepCount)")
                            Text("Current: \(active.currentStep)")
                            Divider()
                            Button(role: .destructive) {
                                exitRecipe()
                            } label: {
                                Label("Exit Recipe", systemImage: "stop.circle")
                            }
                        } label: {
                            Image(systemName: "list.bullet.clipboard.fill")
                                .foregroundColor(.green)
                        }
                    } else {
                        // Show button to start a recipe
                        Button(action: {
                            showingRecipeMenu = true
                        }) {
                            Image(systemName: "list.bullet.clipboard")
                        }
                    }

                    // Session info button
                    Button(action: {
                        showingSessionInfo = true
                    }) {
                        Image(systemName: "info.circle")
                    }

                    // Auto-scroll toggle button (always visible)
                    Button(action: {
                        toggleAutoScroll()
                    }) {
                        Image(systemName: autoScrollEnabled ? "arrow.down.circle.fill" : "arrow.down.circle")
                            .foregroundColor(autoScrollEnabled ? .blue : .gray)
                    }

                    // Compact button
                    Button(action: {
                        if wasRecentlyCompacted {
                            showingAlreadyCompactedAlert = true
                        } else {
                            showingCompactConfirmation = true
                        }
                    }) {
                        if isCompacting {
                            ProgressView()
                        } else {
                            Image(systemName: "rectangle.compress.vertical")
                                .foregroundColor(wasRecentlyCompacted ? .green : .primary)
                        }
                    }
                    .disabled(isCompacting)

                    Button(action: {
                        isRefreshingMessages = true
                        Task {
                            await client.requestSessionRefresh(sessionId: session.id.uuidString.lowercased())
                            await MainActor.run { isRefreshingMessages = false }
                        }
                    }) {
                        if isRefreshingMessages {
                            ProgressView()
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .disabled(isRefreshingMessages)

                    // Share logs with agent button
                    Button(action: {
                        shareLogsWithAgent()
                    }) {
                        if isSharingLogs {
                            ProgressView()
                        } else {
                            Image(systemName: "doc.text.magnifyingglass")
                        }
                    }
                    .disabled(isSharingLogs || !client.isConnected)

                    // Queue remove button
                    if settings.queueEnabled && session.isInQueue {
                        Button(action: {
                            removeFromQueue(session)
                        }) {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundColor(.orange)
                        }
                    }

                }
            }
            #else
            ToolbarItem(placement: .automatic) {
                HStack(spacing: 16) {
                    // Driving mode: this session, driven from the headset
                    Button(action: { drivingMode.enter(preferred: session.id) }) {
                        Image(systemName: "car.fill")
                    }
                    .help("Driving mode (Cmd+Shift+D)")
                    .accessibilityIdentifier("enterDrivingModeButton")

                    // Stop speech button (only visible when speaking)
                    if voiceOutput.isSpeaking {
                        Button(action: { voiceOutput.stop() }) {
                            Image(systemName: "speaker.slash.fill")
                                .foregroundColor(.red)
                        }
                        .help("Stop speaking (Cmd+.)")
                        .keyboardShortcut(".", modifiers: [.command])
                    }

                    // Kill session button
                    Button(action: {
                        // ⌘K is also the Command Palette menu item. Whichever of the
                        // two lines appears after a ⌘K is the one that won.
                        LogManager.shared.log("Toolbar: Cancel Prompt fired (⌘K or a click) for session \(session.id.uuidString.lowercased()); showing the confirmation", category: "ConversationView")
                        showingKillConfirmation = true
                    }) {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(.red)
                    }
                    .help("Cancel prompt (Cmd+K)")
                    .keyboardShortcut("k", modifiers: [.command])

                    // Recipe button - shows active recipe or opens menu
                    if let active = activeRecipe {
                        // Show active recipe with exit option
                        Menu {
                            Text("\(active.recipeLabel) - Step \(active.stepCount)")
                            Text("Current: \(active.currentStep)")
                            Divider()
                            Button(role: .destructive) {
                                exitRecipe()
                            } label: {
                                Label("Exit Recipe", systemImage: "stop.circle")
                            }
                        } label: {
                            Image(systemName: "list.bullet.clipboard.fill")
                                .foregroundColor(.green)
                        }
                        .help("Active recipe menu")
                    } else {
                        // Show button to start a recipe
                        Button(action: {
                            showingRecipeMenu = true
                        }) {
                            Image(systemName: "list.bullet.clipboard")
                        }
                        .help("Run recipe (Cmd+Shift+R)")
                        .keyboardShortcut("r", modifiers: [.command, .shift])
                    }

                    // Session info button
                    Button(action: {
                        showingSessionInfo = true
                    }) {
                        Image(systemName: "info.circle")
                    }
                    .help("Session info (Cmd+I)")
                    .keyboardShortcut("i", modifiers: [.command])

                    // Auto-scroll toggle button (always visible)
                    Button(action: {
                        toggleAutoScroll()
                    }) {
                        Image(systemName: autoScrollEnabled ? "arrow.down.circle.fill" : "arrow.down.circle")
                            .foregroundColor(autoScrollEnabled ? .blue : .gray)
                    }
                    .help("Toggle auto-scroll")

                    // Compact button
                    Button(action: { askToCompact() }) {
                        if isCompacting {
                            ProgressView()
                        } else {
                            Image(systemName: "rectangle.compress.vertical")
                                .foregroundColor(wasRecentlyCompacted ? .green : .primary)
                        }
                    }
                    .disabled(isCompacting)
                    .help("Compact session history")

                    Button(action: { refreshMessages() }) {
                        if isRefreshingMessages {
                            ProgressView()
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .disabled(isRefreshingMessages)
                    .help("Refresh session (Cmd+R)")
                    .keyboardShortcut("r", modifiers: [.command])

                    // Share logs with agent button
                    Button(action: {
                        shareLogsWithAgent()
                    }) {
                        if isSharingLogs {
                            ProgressView()
                        } else {
                            Image(systemName: "doc.text.magnifyingglass")
                        }
                    }
                    .disabled(isSharingLogs || !client.isConnected)
                    .help("Share logs with agent")

                    // Queue remove button
                    if settings.queueEnabled && session.isInQueue {
                        Button(action: {
                            removeFromQueue(session)
                        }) {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundColor(.orange)
                        }
                        .help("Remove from queue")
                    }

                }
            }
            #endif
        }
        // Clear the loading spinner as soon as messages arrive, regardless of
        // which branch the ZStack is showing. The onChange(of: messages.count)
        // inside the List only fires when the List is in the hierarchy (i.e.,
        // when isLoading == false), so without this outer observer messages can
        // arrive and sit in the @FetchRequest while the spinner stays visible
        // for the full 5-second timeout. See tmux-untethered-cho.
        .onChange(of: messages.count) { _, newCount in
            if isLoading && newCount > 0 {
                LogManager.shared.log("⏱️ [ConversationView] Messages arrived (\(newCount)) while loading, hiding spinner", category: "ConversationView")
                isLoading = false
            }
        }
        .overlay(alignment: .top) {
            if showingCopyConfirmation {
                Text(compactSuccessMessage ?? copyConfirmationMessage)
                    .font(.caption)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.green.opacity(0.9))
                    .foregroundColor(.white)
                    .cornerRadius(8)
                    .padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }

        // Kill session confirmation
        .alert("Stop Session?", isPresented: $showingKillConfirmation) {
            Button("Cancel", role: .cancel) { }
            Button("Stop", role: .destructive) {
                killSession()
            }
        } message: {
            Text("This will terminate the current Claude process. The session will be unlocked and you can send a new prompt.")
        }

        // Simple confirmation to prevent accidental compaction (buttons are crowded in toolbar)
        .alert("Compact Session?", isPresented: $showingCompactConfirmation) {
            Button("Cancel", role: .cancel) { }
            Button("Compact", role: .destructive) {
                compactSession()
            }
        }
        .alert("Session Already Compacted", isPresented: $showingAlreadyCompactedAlert) {
            Button("Cancel", role: .cancel) { }
            Button("Compact Again", role: .destructive) {
                showingCompactConfirmation = true
            }
        } message: {
            if let timestamp = compactionTimestamps[session.id] {
                Text("This session was compacted \(timestamp.relativeFormatted()).\n\nCompact again?")
            } else {
                Text("This session was recently compacted.\n\nCompact again?")
            }
        }
        .sheet(isPresented: $showingRenameSheet) {
            RenameSessionView(
                sessionName: $newSessionName,
                onSave: {
                    renameSession(newName: newSessionName)
                    showingRenameSheet = false
                },
                onCancel: {
                    showingRenameSheet = false
                }
            )
        }
        .sheet(isPresented: $showingSessionInfo) {
            SessionInfoView(session: session, settings: settings, client: client)
                .environment(\.managedObjectContext, viewContext)
        }
        .sheet(isPresented: $showingRecipeMenu) {
            RecipeMenuView(client: client, sessionId: session.id.uuidString.lowercased(), workingDirectory: session.workingDirectory, settings: settings)
        }
        // "View Full" sheet — presented at ConversationView level (above the List)
        // so incoming messages, pruning, and List cell recycling can't dismiss it.
        .sheet(item: $fullMessageSnapshot) { snapshot in
            MessageDetailView(
                snapshot: snapshot,
                voiceOutput: voiceOutput,
                onInferName: handleInferName
            )
            .environment(\.managedObjectContext, viewContext)
        }
        .onAppear {
            // Re-enable auto-scroll when the view appears (handles navigation back to
            // session). Landing on the latest message is done by the List's onAppear.
            LogManager.shared.log("👁️ [AutoScroll] View appeared, resetting state", category: "ConversationView")
            autoScrollEnabled = true  // Re-enable auto-scroll on view appear
            LogManager.shared.log("👁️ [AutoScroll] Auto-scroll enabled on view appear", category: "ConversationView")

            loadSessionIfNeeded()
            setupVoiceInput()
            #if os(macOS)
            wireVoiceSend()
            #endif

            // Restore draft text for this session
            let sessionID = session.id.uuidString.lowercased()
            let draftText = draftManager.getDraft(sessionID: sessionID)

            // Only set if there's actual draft text to avoid triggering onChange unnecessarily
            if !draftText.isEmpty {
                promptText = draftText
            }

            // Restore compaction state for this session
            if compactionTimestamps[session.id] != nil {
                wasRecentlyCompacted = true
            } else {
                wasRecentlyCompacted = false
            }

            // Initialize provider selection from settings default
            selectedProvider = settings.defaultProvider
        }
        .onChange(of: promptText) { oldValue, newValue in
            // Only save draft if value actually changed (prevents duplicate saves on restoration)
            guard oldValue != newValue else { return }

            // Auto-save draft as user types
            let sessionID = session.id.uuidString.lowercased()
            draftManager.saveDraft(sessionID: sessionID, text: newValue)
        }
        .onDisappear {
            // Clear active session for smart speaking
            ActiveSessionManager.shared.clearActiveSession()

            // Unsubscribe when leaving the conversation
            client.unsubscribe(sessionId: session.id.uuidString.lowercased())

            // Reset flag so next onAppear triggers a fresh subscribe
            // This ensures messages are refreshed when navigating back to session
            hasSubscribedThisAppear = false

            #if os(macOS)
            // Stop routing the headset/mic-button send through this (now-gone) view.
            headsetManager.sendVoicePrompt = nil
            #endif
        }
        // Listen for the file-uploaded response to our log share. Filtered by
        // pendingLogFilename + the "logs-" prefix inside handleLogUploadResponse
        // so we never grab a response intended for a concurrent ResourcesManager
        // upload. SwiftUI manages the subscription lifecycle (no AnyCancellable).
        .onReceive(client.$fileUploadResponse.compactMap { $0 }) { response in
            handleLogUploadResponse(response)
        }
        .onReceive(NotificationCenter.default.publisher(for: .sessionHistoryDidUpdate)) { notification in
            // Refresh view when session_history adds new messages (e.g., after backend reconnection)
            // This ensures UI updates even when @FetchRequest doesn't auto-refresh
            if let notificationSessionId = notification.userInfo?["sessionId"] as? String,
               notificationSessionId == session.id.uuidString.lowercased() {
                LogManager.shared.log("📚 [ConversationView] Received sessionHistoryDidUpdate for current session, refreshing context", category: "ConversationView")
                viewContext.refresh(session, mergeChanges: true)
            }
        }
        // iOS foreground return: onDisappear does NOT fire when the app is
        // backgrounded, so hasSubscribedThisAppear stays true and blocks the
        // re-subscribe that onAppear would otherwise issue. Drive it here
        // instead via scenePhase so messages accumulated in the background
        // are fetched without the user having to hit refresh.
        .onChange(of: scenePhase) { oldPhase, newPhase in
            guard newPhase == .active, oldPhase != .active else { return }
            guard !(session.isLocallyCreated && session.messageCount == 0) else { return }
            guard hasSubscribedThisAppear else { return }
            hasSubscribedThisAppear = false
            client.refreshSubscription(sessionId: session.id.uuidString.lowercased())
            // Restore so the next foreground return also triggers a refresh.
            hasSubscribedThisAppear = true
        }
        // macOS NavigationSplitView session switch: SwiftUI reuses the same
        // ConversationView instance when the user clicks a different sidebar
        // entry — onDisappear/onAppear do NOT fire, so hasSubscribedThisAppear
        // stays true and the new session never gets subscribed.
        .onChange(of: session.id) { oldId, newId in
            client.unsubscribe(sessionId: oldId.uuidString.lowercased())
            hasSubscribedThisAppear = false
            // Reset in-flight share-logs state so a late upload response for the
            // previous session can't send its review prompt to the new one.
            // (macOS reuses this view instance across sidebar switches.)
            isSharingLogs = false
            #if os(macOS)
            // The reused view instance now represents a new session — re-capture so the
            // headset/mic-button send targets the NEW session, not the stale one.
            wireVoiceSend()
            #endif
            pendingLogFilename = nil
            loadSessionIfNeeded()
        }
        .swipeToBack()
        #if os(macOS)
        .pushToTalk(voiceInput: voiceInput)
        // The Session menu and the command palette post these. Nothing received
        // them, so Refresh Session, Compact Session and Session Info did nothing
        // from the menu bar or the palette; only the toolbar buttons worked.
        .onReceive(NotificationCenter.default.publisher(for: .refreshSession)) { _ in
            refreshMessages()
        }
        .onReceive(NotificationCenter.default.publisher(for: .compactSession)) { _ in
            askToCompact()
        }
        .onReceive(NotificationCenter.default.publisher(for: .showSessionInfo)) { _ in
            showingSessionInfo = true
        }
        #endif
    }

    #if os(macOS)
    /// Fetch this session's messages again. One refresh at a time.
    private func refreshMessages() {
        guard !isRefreshingMessages else { return }
        isRefreshingMessages = true
        Task {
            await client.requestSessionRefresh(sessionId: session.id.uuidString.lowercased())
            await MainActor.run { isRefreshingMessages = false }
        }
    }

    /// Ask before compacting, or say that it was just done.
    private func askToCompact() {
        guard !isCompacting else { return }
        if wasRecentlyCompacted {
            showingAlreadyCompactedAlert = true
        } else {
            showingCompactConfirmation = true
        }
    }
    #endif
    
    private func setupVoiceInput() {
        voiceInput.requestAuthorization { authorized in
            if !authorized {
                LogManager.shared.log("Speech recognition not authorized", category: "ConversationView")
            }
        }
    }

    private func loadSessionIfNeeded() {
        // Guard against redundant subscribes within the same onAppear cycle
        // This prevents duplicate subscriptions when SwiftUI re-renders
        guard !hasSubscribedThisAppear else {
            LogManager.shared.log("⏱️ loadSessionIfNeeded SKIPPED - already subscribed this appear cycle", category: "ConversationView")
            return
        }

        let loadStart = Date()

        LogManager.shared.log("⏱️ loadSessionIfNeeded START - session: \(self.session.id.uuidString.lowercased().prefix(8))... (existing messages: \(self.messages.count))", category: "ConversationView")

        hasSubscribedThisAppear = true

        // If messages already exist in CoreData, skip loading indicator
        // Landing on the latest message is done by the List's onAppear
        if !messages.isEmpty {
            let elapsedMs = Int(Date().timeIntervalSince(loadStart) * 1000)
            LogManager.shared.log("⏱️ +\(elapsedMs)ms - messages already cached (\(self.messages.count)), skipping loading indicator", category: "ConversationView")
            isLoading = false
        } else {
            isLoading = true
        }

        // Mark session as active for smart speaking
        ActiveSessionManager.shared.setActiveSession(session.id)
        let activeSessionMs = Int(Date().timeIntervalSince(loadStart) * 1000)
        LogManager.shared.log("⏱️ +\(activeSessionMs)ms - setActiveSession complete", category: "ConversationView")

        // Clear unread count when opening session
        session.unreadCount = 0
        try? viewContext.save()
        let clearedUnreadMs = Int(Date().timeIntervalSince(loadStart) * 1000)
        LogManager.shared.log("⏱️ +\(clearedUnreadMs)ms - cleared unread count", category: "ConversationView")

        // Subscribe unless this is a brand-new locally-created session that
        // hasn't been pushed to backend yet. The "Session not found" branch
        // the old `messageCount > 0` gate was avoiding only fires for sessions
        // the backend has never seen, which is exactly `isLocallyCreated &&
        // messageCount == 0`. Backend-known sessions can have messageCount=0
        // locally (recent_sessions hadn't merged into CoreData yet, never
        // opened, etc.) and the old gate silently dropped them — leaving
        // backend writes ungated and the iPhone never seeing replies. See
        // tmux-untethered-9o9.
        let subscribeMs = Int(Date().timeIntervalSince(loadStart) * 1000)
        let skipSubscribe = session.isLocallyCreated && session.messageCount == 0
        if !skipSubscribe {
            LogManager.shared.log("⏱️ +\(subscribeMs)ms - subscribing (messageCount=\(self.session.messageCount), locallyCreated=\(self.session.isLocallyCreated))", category: "ConversationView")
            client.subscribe(sessionId: session.id.uuidString.lowercased())
        } else {
            LogManager.shared.log("⏱️ +\(subscribeMs)ms - skipping subscribe (locally-created new session, no backend file yet)", category: "ConversationView")
        }

        // Fallback timeout to hide loading indicator if messages don't arrive
        // Only needed when isLoading was set to true (no cached messages)
        if isLoading {
            DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) {
                if self.isLoading {
                    let timeoutMs = Int(Date().timeIntervalSince(loadStart) * 1000)
                    LogManager.shared.log("⏱️ +\(timeoutMs)ms - loading indicator hidden (5s timeout fallback)", category: "ConversationView")
                    self.isLoading = false
                }
            }
        }
    }
    
    private func renameSession(newName: String) {
        let trimmedName = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return }

        // Create or update CDUserSession with custom name
        let fetchRequest = CDUserSession.fetchUserSession(id: session.id)
        let userSession: CDUserSession
        if let existing = try? viewContext.fetch(fetchRequest).first {
            userSession = existing
        } else {
            userSession = CDUserSession(context: viewContext)
            userSession.id = session.id
            userSession.createdAt = Date()
        }
        userSession.customName = trimmedName

        // Save to CoreData
        do {
            try viewContext.save()
            LogManager.shared.log("📝 [ConversationView] Renamed session to: \(trimmedName)", category: "ConversationView")
        } catch {
            LogManager.shared.log("❌ [ConversationView] Failed to rename session: \(error)", category: "ConversationView")
        }
    }

    #if os(macOS)
    /// Inject this view's rich `sendPromptText` as the session reducer's send, so a
    /// reducer-driven finalize (headset tap/release, mic-button stop, or silence
    /// timeout) sends through the same path as a typed/queued message — new-session vs
    /// resume, ghost, provider, draft-clear, queue. Captures `self`; re-invoked on
    /// appear and on session switch (the macOS view instance is reused) so the captured
    /// `@ObservedObject session` always targets the current session. `@State` reads
    /// (ghost, provider) stay live through their wrappers. Cleared on disappear.
    private func wireVoiceSend() {
        headsetManager.sendVoicePrompt = { text in
            sendPromptText(text)
            return true
        }
    }
    #endif

    private func sendPromptText(_ text: String) {
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty else { return }

        // Reset compaction feedback state when user sends a message
        wasRecentlyCompacted = false

        let sessionId = session.id.uuidString.lowercased()

        // Clear draft after successful send
        draftManager.clearDraft(sessionID: sessionId)

        // Add to queue if enabled
        if settings.queueEnabled {
            addToQueue(session)
        }

        // Note: Priority queue auto-add now happens in VoiceCodeClient.turn_complete handler
        // This ensures sessions are only added after successful response (no ghost sessions)

        // Determine if this is a new session (no messages yet) or existing session
        let isNewSession = session.messageCount == 0

        // Ghost is resumed-session only; never honor a stale toggle on a new send.
        let ghost = ghostMode && canGhost && !isNewSession

        // Create optimistic message. On a ghost send this renders the *task X*
        // the user typed; the backend later returns the effective prompt P via
        // the `ghost_prompt` event, which reconciles this same bubble. Register
        // the bubble's id so that event targets THIS row precisely — not merely
        // "the latest sending message", which a follow-up send could displace.
        let ghostSend = ghost
        let ghostSessionId = session.id
        let syncManager = client.sessionSyncManager
        syncManager.createOptimisticMessage(sessionId: session.id, text: trimmedText) { messageId in
            LogManager.shared.log("Created optimistic message: \(messageId)", category: "ConversationView")
            if ghostSend {
                syncManager.registerPendingGhost(sessionId: ghostSessionId, messageId: messageId)
            }
        }

        // Send prompt to backend
        // - New sessions: use new_session_id (backend will create .jsonl file)
        // - Existing sessions: use resume_session_id (backend appends to existing file)
        // - Ghost: resume_session_id + ghost:true (backend forks to author P)
        let message = PromptMessageBuilder.build(
            text: trimmedText,
            sessionId: sessionId,
            workingDirectory: session.workingDirectory,
            isNewSession: isNewSession,
            provider: selectedProvider,
            systemPrompt: settings.systemPrompt,
            ghost: ghost
        )

        if isNewSession {
            LogManager.shared.log("📤 [ConversationView] Sending prompt with new_session_id: \(sessionId), provider: \(selectedProvider)", category: "ConversationView")
        } else {
            LogManager.shared.log("📤 [ConversationView] Sending prompt with resume_session_id: \(sessionId), ghost: \(ghost)", category: "ConversationView")
        }

        client.sendMessage(message)

        // Ghost is a deliberate per-task action: reset the toggle after each
        // send so the next ordinary message is not accidentally ghosted.
        if ghost {
            ghostMode = false
        }
    }

    // MARK: - Share Logs With Agent

    /// Capture recent logs, upload them as a resource to the session's working
    /// directory, then (on the file-uploaded response) prompt the agent to read
    /// them. See `handleLogUploadResponse` for the second half of the flow.
    private func shareLogsWithAgent() {
        isSharingLogs = true
        LogManager.shared.log("Share logs initiated for session \(session.id)", category: "ShareLogs")

        let logs = LogManager.shared.getRecentLogs(maxBytes: 100_000)

        guard !logs.isEmpty else {
            LogManager.shared.log("No logs available to share", category: "ShareLogs")
            copyConfirmationMessage = "No logs available"
            withAnimation { showingCopyConfirmation = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                withAnimation { showingCopyConfirmation = false }
            }
            isSharingLogs = false
            return
        }

        guard let logData = logs.data(using: .utf8) else {
            LogManager.shared.log("Failed to encode logs", category: "ShareLogs")
            isSharingLogs = false
            return
        }

        let base64Content = logData.base64EncodedString()
        let timestamp = DateFormatter.logFileTimestamp.string(from: Date())
        let filename = "\(ShareLogsMessageBuilder.logFilenamePrefix)\(timestamp).txt"

        // Store the expected filename so the .onReceive handler can match it.
        pendingLogFilename = filename

        let uploadMessage = ShareLogsMessageBuilder.uploadMessage(
            filename: filename,
            base64Content: base64Content,
            storageLocation: session.workingDirectory
        )

        LogManager.shared.log("Uploading logs: \(filename) (\(logData.count) bytes) to \(session.workingDirectory)", category: "ShareLogs")
        client.sendMessage(uploadMessage)

        // Timeout: if no response in 30s, reset state.
        DispatchQueue.main.asyncAfter(deadline: .now() + 30.0) {
            if isSharingLogs {
                pendingLogFilename = nil
                isSharingLogs = false
                LogManager.shared.log("Share logs timed out", category: "ShareLogs")
                copyConfirmationMessage = "Log sharing timed out"
                withAnimation { showingCopyConfirmation = true }
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                    withAnimation { showingCopyConfirmation = false }
                }
            }
        }
    }

    /// Called by `.onReceive` when `fileUploadResponse` fires. Filters to only
    /// handle responses for our log upload (not ResourcesManager uploads), then
    /// sends the review prompt using the actual filename from the response.
    private func handleLogUploadResponse(_ response: (filename: String, success: Bool)) {
        guard ShareLogsMessageBuilder.isLogUploadResponse(filename: response.filename, pendingFilename: pendingLogFilename),
              let expected = pendingLogFilename else { return }
        pendingLogFilename = nil

        let actualFilename = response.filename

        // Defensive: the backend currently only emits file-uploaded with
        // success=true, but if a failure path is ever added, surface it instead
        // of sending a prompt that references a file that wasn't written.
        guard response.success else {
            LogManager.shared.log("Log upload failed: \(actualFilename) (requested: \(expected))", category: "ShareLogs")
            isSharingLogs = false
            copyConfirmationMessage = ShareLogsMessageBuilder.confirmationMessage(success: false)
            withAnimation { showingCopyConfirmation = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                withAnimation { showingCopyConfirmation = false }
            }
            return
        }

        LogManager.shared.log("Upload confirmed: \(actualFilename) (requested: \(expected))", category: "ShareLogs")

        // Build the prompt following the same wire format as sendPromptText().
        let sessionId = session.id.uuidString.lowercased()
        let promptText = ShareLogsMessageBuilder.promptText(forFilename: actualFilename)
        let isNewSession = session.messageCount == 0

        // Create optimistic message so the user sees the prompt immediately.
        client.sessionSyncManager.createOptimisticMessage(sessionId: session.id, text: promptText) { _ in }

        // Add to queue if enabled (matches sendPromptText()).
        if settings.queueEnabled {
            addToQueue(session)
        }

        let promptMessage = ShareLogsMessageBuilder.promptMessage(
            actualFilename: actualFilename,
            sessionId: sessionId,
            workingDirectory: session.workingDirectory,
            isNewSession: isNewSession,
            provider: selectedProvider,
            systemPrompt: settings.systemPrompt
        )

        client.sendMessage(promptMessage)

        isSharingLogs = false
        copyConfirmationMessage = ShareLogsMessageBuilder.confirmationMessage(success: true)
        withAnimation { showingCopyConfirmation = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            withAnimation { showingCopyConfirmation = false }
        }
        LogManager.shared.log("Logs shared successfully: \(actualFilename)", category: "ShareLogs")
    }

    private func copySessionID() {
        // Copy session ID to clipboard
        ClipboardUtility.copy(session.id.uuidString.lowercased())

        // Trigger haptic feedback
        ClipboardUtility.triggerSuccessHaptic()

        // Show confirmation banner with specific message
        copyConfirmationMessage = "Session ID copied to clipboard"
        withAnimation {
            showingCopyConfirmation = true
        }

        // Hide confirmation after 2 seconds
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            withAnimation {
                showingCopyConfirmation = false
            }
        }
    }
    
    private func exportSessionToPlainText() {
        // Format session header
        var exportText = "# \(session.displayName(context: viewContext))\n"
        exportText += "Session ID: \(session.id.uuidString.lowercased())\n"
        exportText += "Working Directory: \(session.workingDirectory)\n"

        let dateFormatter = DateFormatter()
        dateFormatter.dateStyle = .medium
        dateFormatter.timeStyle = .short
        exportText += "Exported: \(dateFormatter.string(from: Date()))\n"
        exportText += "\n---\n\n"

        // Fetch ALL messages for export (not just the displayed 50)
        let exportFetchRequest = CDMessage.fetchRequest()
        exportFetchRequest.predicate = NSPredicate(format: "sessionId == %@", session.id as CVarArg)
        exportFetchRequest.sortDescriptors = [NSSortDescriptor(keyPath: \CDMessage.timestamp, ascending: true)]

        do {
            let allMessages = try viewContext.fetch(exportFetchRequest)
            exportText += "Message Count: \(allMessages.count)\n\n"

            // Add all messages in chronological order
            for message in allMessages {
                let roleLabel = message.role == "user" ? "User" : "Assistant"
                exportText += "[\(roleLabel)]\n"
                exportText += "\(message.text)\n\n"
            }
        } catch {
            LogManager.shared.log("❌ Failed to fetch messages for export: \(error)", category: "ConversationView")
            exportText += "Error: Failed to export messages\n"
        }

        // Copy to clipboard
        ClipboardUtility.copy(exportText)

        // Show confirmation banner
        withAnimation {
            showingCopyConfirmation = true
        }

        // Hide confirmation after 2 seconds
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            withAnimation {
                showingCopyConfirmation = false
            }
        }
    }
    
    private func copyErrorToClipboard(_ error: String) {
        // Copy error to clipboard
        ClipboardUtility.copy(error)

        // Trigger haptic feedback
        ClipboardUtility.triggerSuccessHaptic()

        // Show confirmation banner
        copyConfirmationMessage = "Error copied to clipboard"
        withAnimation {
            showingCopyConfirmation = true
        }

        // Hide confirmation after 2 seconds
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            withAnimation {
                showingCopyConfirmation = false
            }
        }
    }

    private func killSession() {
        let sessionId = session.id.uuidString.lowercased()
        LogManager.shared.log("🛑 [ConversationView] Killing session: \(sessionId)", category: "ConversationView")

        // Trigger haptic feedback (warning uses success haptic as fallback on macOS)
        ClipboardUtility.triggerSuccessHaptic()

        // Send kill request
        client.killSession(sessionId: sessionId)

        // Show confirmation banner
        copyConfirmationMessage = "Session stopped"
        withAnimation {
            showingCopyConfirmation = true
        }

        // Hide confirmation after 2 seconds
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            withAnimation {
                showingCopyConfirmation = false
            }
        }
    }

    private func compactSession() {
        isCompacting = true

        Task {
            do {
                let result = try await client.compactSession(sessionId: session.id.uuidString.lowercased())

                await MainActor.run {
                    isCompacting = false

                    // Set green state
                    wasRecentlyCompacted = true
                    compactionTimestamps[session.id] = Date()

                    // Show success message
                    compactSuccessMessage = "Session compacted"

                    withAnimation {
                        showingCopyConfirmation = true
                    }

                    // Refresh session to update message count
                    Task {
                        await client.requestSessionRefresh(sessionId: session.id.uuidString.lowercased())
                    }

                    // Hide confirmation after 3 seconds
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                        withAnimation {
                            showingCopyConfirmation = false
                            compactSuccessMessage = nil
                        }
                    }
                }
            } catch {
                await MainActor.run {
                    isCompacting = false
                    LogManager.shared.log("❌ [ConversationView] Compaction failed: \(error.localizedDescription)", category: "ConversationView")
                    // Could show error alert here
                }
            }
        }
    }

    /// Scroll to the bottom anchor after a short debounce, unless a later
    /// schedule supersedes this one or the user has turned auto-scroll off or
    /// opened the View Full sheet in the meantime.
    private func scheduleAutoScroll(_ proxy: ScrollViewProxy, reason: String) {
        // Coalesce concurrent schedules via a generation token so a stale scroll
        // (scheduled against an earlier message set during launch churn) cannot
        // fire against a later, different set.
        scrollGeneration += 1
        let scheduled = scrollGeneration
        LogManager.shared.log("📨 New messages (\(reason)), scheduling scroll (gen \(scheduled))", category: "ConversationView")

        // Debounce scroll to avoid triggering during layout calculations.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            // Superseded by a newer scroll → drop this one.
            guard AutoScrollDecision.isCurrent(
                    scheduledGeneration: scheduled,
                    currentGeneration: self.scrollGeneration) else { return }
            // Re-gate (no counts): the user may have toggled auto-scroll off or
            // opened the View Full sheet during the debounce window.
            guard AutoScrollDecision.shouldStillScroll(
                    autoScrollEnabled: self.autoScrollEnabled,
                    isSheetOpen: self.fullMessageSnapshot != nil) else { return }
            LogManager.shared.log("📨 Scrolling to bottom anchor (debounced, gen \(scheduled))", category: "ConversationView")
            proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
        }
    }

    private func toggleAutoScroll() {
        LogManager.shared.log("🔘 [AutoScroll] Toggle button tapped, current state: \(autoScrollEnabled ? "enabled" : "disabled")", category: "ConversationView")
        if autoScrollEnabled {
            // Disable auto-scroll
            LogManager.shared.log("🔘 [AutoScroll] Disabling via manual toggle", category: "ConversationView")
            autoScrollEnabled = false
        } else {
            // Re-enable auto-scroll and jump to bottom
            LogManager.shared.log("🔘 [AutoScroll] Re-enabling via manual toggle and jumping to bottom", category: "ConversationView")
            autoScrollEnabled = true

            if let proxy = scrollProxy, !messages.isEmpty {
                LogManager.shared.log("🔘 [AutoScroll] Scrolling to bottom anchor", category: "ConversationView")
                // Note: Removed withAnimation wrapper to prevent multiple layout passes
                proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
            } else {
                LogManager.shared.log("🔘 [AutoScroll] No scroll proxy or messages available", category: "ConversationView")
            }
        }
    }

    // MARK: - Recipe Orchestration

    private func exitRecipe() {
        client.exitRecipe(sessionId: session.id.uuidString.lowercased())

        // Show confirmation
        compactSuccessMessage = "Recipe exited"
        withAnimation {
            showingCopyConfirmation = true
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            withAnimation {
                showingCopyConfirmation = false
                compactSuccessMessage = nil
            }
        }
    }

    // MARK: - Queue Management

    private func addToQueue(_ session: CDBackendSession) {
        if session.isInQueue {
            // Already in queue - move to end
            let currentPosition = session.queuePosition
            let fetchRequest = CDBackendSession.fetchRequest()
            fetchRequest.predicate = NSPredicate(format: "isInQueue == YES")
            fetchRequest.sortDescriptors = [NSSortDescriptor(keyPath: \CDBackendSession.queuePosition, ascending: false)]
            fetchRequest.fetchLimit = 1

            guard let maxPosition = (try? viewContext.fetch(fetchRequest).first?.queuePosition) else { return }

            // Decrement positions between current and max
            let reorderRequest = CDBackendSession.fetchRequest()
            reorderRequest.predicate = NSPredicate(
                format: "isInQueue == YES AND queuePosition > %d AND id != %@",
                currentPosition,
                session.id as CVarArg
            )

            if let sessionsToReorder = try? viewContext.fetch(reorderRequest) {
                for s in sessionsToReorder {
                    s.queuePosition -= 1
                }
            }

            session.queuePosition = maxPosition
            session.queuedAt = Date()
        } else {
            // New to queue - add at end
            let fetchRequest = CDBackendSession.fetchRequest()
            fetchRequest.predicate = NSPredicate(format: "isInQueue == YES")
            fetchRequest.sortDescriptors = [NSSortDescriptor(keyPath: \CDBackendSession.queuePosition, ascending: false)]
            fetchRequest.fetchLimit = 1

            let maxPosition = (try? viewContext.fetch(fetchRequest).first?.queuePosition) ?? 0

            session.isInQueue = true
            session.queuePosition = maxPosition + 1
            session.queuedAt = Date()
        }

        do {
            try viewContext.save()
            LogManager.shared.log("✅ [Queue] Added session to queue at position \(session.queuePosition)", category: "ConversationView")
        } catch {
            LogManager.shared.log("❌ [Queue] Failed to add session to queue: \(error)", category: "ConversationView")
        }
    }

    private func removeFromQueue(_ session: CDBackendSession) {
        guard session.isInQueue else { return }

        let removedPosition = session.queuePosition
        session.isInQueue = false
        session.queuePosition = 0
        session.queuedAt = nil

        // Reorder remaining queue items
        let fetchRequest = CDBackendSession.fetchRequest()
        fetchRequest.predicate = NSPredicate(format: "isInQueue == YES AND queuePosition > %d", removedPosition)

        let sessionsToReorder = (try? viewContext.fetch(fetchRequest)) ?? []
        for s in sessionsToReorder {
            s.queuePosition -= 1
        }

        do {
            try viewContext.save()
            LogManager.shared.log("✅ [Queue] Removed session from queue, reordered \(sessionsToReorder.count) sessions", category: "ConversationView")
        } catch {
            LogManager.shared.log("❌ [Queue] Failed to remove session from queue: \(error)", category: "ConversationView")
        }
    }
}

extension ConversationView {
    /// Constant, always-present scroll target. The List appends a zero-height row
    /// with this id after ForEach(messages), so the anchor is always the last row
    /// and its index path is always valid. Scrolling to it can never raise the
    /// invalid-index-path exception that scrolling to a prunable messages.last?.id
    /// did. This is the single permitted scrollTo target — never pass a CDMessage.id.
    static let bottomAnchorID = "conversation-bottom-anchor"
}


// Note: Date.relativeFormatted() is defined in Utils/RelativeTimeText.swift

// MARK: - Share Logs Message Building

/// Pure, testable builders for the share-logs-with-agent WebSocket messages.
/// Extracted from `ConversationView` so the wire format can be unit-tested
/// without instantiating a SwiftUI view. The View's `shareLogsWithAgent` /
/// `handleLogUploadResponse` delegate to these.
enum ShareLogsMessageBuilder {
    /// Filename prefix shared by the upload (`shareLogsWithAgent`), the response
    /// filter (`isLogUploadResponse`), and `ResourcesManager`'s foreign-response
    /// guard. Single source of truth so those sites can't drift apart.
    static let logFilenamePrefix = "logs-"

    /// Prompt text sent to the agent after the log file is uploaded.
    static func promptText(forFilename filename: String) -> String {
        "I've shared app logs at .untethered/resources/\(filename) — please read and review them for issues."
    }

    /// `upload_file` message shipping the base64-encoded logs to the session's
    /// working directory (NOT the global resourceStorageLocation setting).
    static func uploadMessage(filename: String, base64Content: String, storageLocation: String) -> [String: Any] {
        [
            "type": "upload_file",
            "filename": filename,
            "content": base64Content,
            "storage_location": storageLocation
        ]
    }

    /// `prompt` message telling the agent to read the uploaded log file. Matches
    /// the wire format of `sendPromptText()`: `resume_session_id` for existing
    /// sessions, `new_session_id` + `provider` for new ones, plus
    /// `working_directory` and an optional non-empty `system_prompt`.
    static func promptMessage(actualFilename: String,
                              sessionId: String,
                              workingDirectory: String,
                              isNewSession: Bool,
                              provider: String,
                              systemPrompt: String) -> [String: Any] {
        var message: [String: Any] = [
            "type": "prompt",
            "text": promptText(forFilename: actualFilename),
            "working_directory": workingDirectory
        ]

        if isNewSession {
            message["new_session_id"] = sessionId
            message["provider"] = provider
        } else {
            message["resume_session_id"] = sessionId
        }

        if !systemPrompt.isEmpty {
            message["system_prompt"] = systemPrompt
        }

        return message
    }

    /// Whether a `file-uploaded` response belongs to our log share (vs a
    /// concurrent ResourcesManager upload). Requires a pending log filename and
    /// the `"logs-"` prefix the share flow always uses.
    static func isLogUploadResponse(filename: String, pendingFilename: String?) -> Bool {
        pendingFilename != nil && filename.hasPrefix(logFilenamePrefix)
    }

    /// Confirmation-banner text shown once the upload response is handled.
    static func confirmationMessage(success: Bool) -> String {
        success ? "Logs shared with agent" : "Log sharing failed"
    }
}

// MARK: - Date Formatter Extension

extension DateFormatter {
    /// Timestamp used to make uploaded log filenames unique: `yyyyMMdd-HHmmss`.
    static let logFileTimestamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter
    }()
}

// MARK: - CoreData Message View

struct CDMessageView: View {
    let message: CDMessage
    let voiceOutput: VoiceOutputManager
    let onInferName: (String) -> Void
    let onViewFull: (MessageSnapshot) -> Void

    var body: some View {
        let _ = RenderTracker.count(Self.self)
        HStack(alignment: .top, spacing: 12) {
            // Role indicator
            Image(systemName: message.role == "user" ? "person.circle.fill" : "cpu")
                .font(.title3)
                .foregroundColor(message.role == "user" ? .blue : .green)

            VStack(alignment: .leading, spacing: 4) {
                // Role label
                Text(message.role.capitalized)
                    .font(.caption)
                    .fontWeight(.semibold)
                    .foregroundColor(.secondary)

                // Message text (truncated for display), with web links tappable
                // Removed .textSelection and .contextMenu to reduce layout overhead
                // Users can tap "View Full" button to access full text and actions
                Text(message.displayAttributedText)
                    .font(.body)
                    .lineLimit(nil)  // displayText is already bounded; no limit needed

                // Show expand button for truncated messages OR for quick actions
                Button(action: { onViewFull(MessageSnapshot(from: message)) }) {
                    HStack(spacing: 4) {
                        if message.isTruncated {
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                                .font(.caption2)
                            Text("View Full")
                                .font(.caption)
                        } else {
                            Image(systemName: "ellipsis.circle")
                                .font(.caption2)
                            Text("Actions")
                                .font(.caption)
                        }
                    }
                    .foregroundColor(.blue)
                }

                // Simplified status and timestamp
                HStack(spacing: 8) {
                    if message.messageStatus == .sending {
                        Image(systemName: "clock")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    } else if message.messageStatus == .error {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption2)
                            .foregroundColor(.red)
                    }

                    Spacer()

                    Text(message.timestamp, style: .time)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
        }
        .padding(12)  // Explicit padding value instead of default
        .background(Color(message.role == "user" ? .systemBlue : .systemGreen).opacity(0.1))
        .cornerRadius(12)
        // No .sheet here — lifted to ConversationView so list cell recycling
        // (and pruning) can't dismiss the open "View Full" sheet.
    }
}

// MARK: - Message Detail View

struct MessageDetailView: View {
    let snapshot: MessageSnapshot
    @ObservedObject var voiceOutput: VoiceOutputManager
    let onInferName: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var showCopiedConfirmation = false
    /// Show the raw Markdown instead of the rendered message (Mac only; Copy always copies the raw text).
    @State private var showsMarkdownSource = false

    /// Live message lookup — keyed on the snapshot's CoreData message UUID.
    /// Streaming messages update live; once confirmed the server stops updating
    /// the row so the text "naturally freezes" at its final value. Returns empty
    /// if the message is pruned/deleted, in which case we fall back to the snapshot.
    @FetchRequest private var liveMessages: FetchedResults<CDMessage>

    init(snapshot: MessageSnapshot, voiceOutput: VoiceOutputManager, onInferName: @escaping (String) -> Void) {
        self.snapshot = snapshot
        self.voiceOutput = voiceOutput
        self.onInferName = onInferName
        _liveMessages = FetchRequest(
            fetchRequest: CDMessage.fetchMessage(id: snapshot.messageId),
            animation: nil
        )
    }

    /// Freshest available text: live CoreData text while the message exists,
    /// snapshot text as a value-type fallback after pruning/deletion. All actions
    /// (display, copy, speech, infer-name) read through this single property.
    private var currentText: String {
        liveMessages.first?.text ?? snapshot.text
    }

    var body: some View {
        NavigationController(minWidth: 500, minHeight: 400) {
            messageDetailContent
        }
    }

    private var messageDetailContent: some View {
        VStack(spacing: 0) {
            ScrollView {
                #if os(macOS)
                SelectableText(text: currentText, fontSize: 14, detectsLinks: true,
                               rendersMarkdown: !showsMarkdownSource)
                    .padding(20)
                    .frame(maxWidth: .infinity, alignment: .leading)
                #else
                SelectableText(text: currentText, detectsLinks: true)
                    .padding()
                #endif
            }

            Divider()

            // Action buttons at bottom for better accessibility
            HStack(spacing: 20) {
                Button(action: {
                    ClipboardUtility.copy(currentText)

                    // Haptic feedback
                    ClipboardUtility.triggerSuccessHaptic()

                    // Show confirmation
                    withAnimation {
                        showCopiedConfirmation = true
                    }

                    // Hide after 1.5 seconds
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        withAnimation {
                            showCopiedConfirmation = false
                        }
                    }
                }) {
                    VStack(spacing: 4) {
                        Image(systemName: showCopiedConfirmation ? "checkmark.circle.fill" : "doc.on.doc")
                            .font(.title2)
                            .foregroundColor(showCopiedConfirmation ? .green : .primary)
                        Text(showCopiedConfirmation ? "Copied!" : "Copy")
                            .font(.caption)
                            .foregroundColor(showCopiedConfirmation ? .green : .primary)
                    }
                }

                Button(action: {
                    if voiceOutput.isSpeaking {
                        voiceOutput.stop()
                    } else {
                        let processedText = TextProcessor.prepareForSpeech(from: currentText)
                        voiceOutput.speak(processedText, workingDirectory: snapshot.workingDirectory, sessionId: snapshot.sessionId)
                    }
                }) {
                    VStack(spacing: 4) {
                        Image(systemName: voiceOutput.isSpeaking ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .font(.title2)
                            .foregroundColor(voiceOutput.isSpeaking ? .red : .primary)
                        Text(voiceOutput.isSpeaking ? "Stop" : "Read Aloud")
                            .font(.caption)
                    }
                }

                Button(action: {
                    onInferName(currentText)
                    dismiss()
                }) {
                    VStack(spacing: 4) {
                        Image(systemName: "sparkles.rectangle.stack")
                            .font(.title2)
                        Text("Infer Name")
                            .font(.caption)
                    }
                }
            }
            .padding()
            .background(Color.systemBackground)
        }
        .navigationTitle("Full Message")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            #if os(macOS)
            ToolbarItem(placement: .automatic) {
                Picker("Display", selection: $showsMarkdownSource) {
                    Text("Formatted").tag(false)
                    Text("Markdown").tag(true)
                }
                .pickerStyle(.segmented)
                .help("Show the message formatted, or as the Markdown it was written in")
            }
            #endif
            ToolbarBuilder.doneButton { dismiss() }
        }
    }
}

#if os(macOS)
/// The Mac shows a full message in its own window rather than a sheet: a window can be
/// resized freely, is not limited to the size of the conversation window, and can sit
/// beside it while the conversation goes on.
enum FullMessageWindow {
    static let id = "full-message"
    static let defaultSize = CGSize(width: 760, height: 720)
}

/// Content of a full-message window: the same view the sheet shows, with Infer Name
/// sent straight to the backend because there is no conversation view behind it.
struct FullMessageWindowContent: View {
    let value: FullMessageWindowValue
    @EnvironmentObject private var client: VoiceCodeClient
    @EnvironmentObject private var voiceOutput: VoiceOutputManager

    var body: some View {
        MessageDetailView(
            snapshot: value.snapshot,
            voiceOutput: voiceOutput,
            onInferName: { text in
                client.requestInferredName(sessionId: value.snapshot.sessionId.uuidString.lowercased(),
                                           messageText: text)
            }
        )
    }
}
#endif

// MARK: - Rename Session View

struct RenameSessionView: View {
    @Binding var sessionName: String
    let onSave: () -> Void
    let onCancel: () -> Void

    var body: some View {
        NavigationController(minWidth: 400, minHeight: 200) {
            renameForm
        }
    }

    private var renameForm: some View {
        Form {
            Section(header: Text("Session Name")) {
                HStack {
                    TextField("Enter session name", text: $sessionName)
                        #if os(iOS)
                        .textInputAutocapitalization(.words)
                        #endif

                    if !sessionName.isEmpty {
                        Button(action: {
                            sessionName = ""
                        }) {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        #if os(macOS)
        .formStyle(.grouped)
        #endif
        .navigationTitle("Rename Session")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarBuilder.cancelAndConfirm(
                confirmTitle: "Save",
                isConfirmDisabled: sessionName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                onCancel: onCancel,
                onConfirm: onSave
            )
        }
    }
}

// MARK: - Voice Input View

struct ConversationVoiceInputView: View {
    @ObservedObject var voiceInput: VoiceInputManager
    let onTranscriptionComplete: (String) -> Void
    #if os(macOS)
    // macOS routes the mic button through the SAME session reducer as the headset so
    // one owner tracks "are we recording" — a headset tap can stop a UI-started
    // recording and the message is sent, not lost. The reducer sends via the
    // ConversationView-injected `sendVoicePrompt` (== `sendPromptText`), so this view
    // no longer sends directly. iOS keeps its legacy direct-to-VoiceInput path.
    @EnvironmentObject private var headsetManager: HeadsetRemoteCommandManager
    #endif

    /// Start recording. macOS → session reducer; iOS → direct.
    private func startRecording() {
        #if os(macOS)
        headsetManager.toggleRecordingFromUI()
        #else
        voiceInput.startRecording()
        #endif
    }

    /// Stop + send. macOS → session reducer finalizes and sends (single send path);
    /// iOS → capture text, stop, send via `onTranscriptionComplete`.
    private func stopRecording() {
        #if os(macOS)
        headsetManager.toggleRecordingFromUI()
        #else
        let text = voiceInput.transcribedText
        voiceInput.stopRecording()
        voiceInput.transcribedText = ""
        if !text.isEmpty {
            DispatchQueue.main.async { onTranscriptionComplete(text) }
        }
        #endif
    }

    var body: some View {
        VStack {
            if voiceInput.isRecording {
                Button(action: { stopRecording() }) {
                    VStack {
                        Image(systemName: "mic.fill")
                            .font(.system(size: 40))
                            .foregroundColor(.red)
                        Text("Tap to Stop")
                            .font(.caption)
                    }
                    .frame(width: 100, height: 100)
                    .background(Color.red.opacity(0.1))
                    .cornerRadius(50)
                }
            } else {
                Button(action: { startRecording() }) {
                    VStack {
                        Image(systemName: "mic")
                            .font(.system(size: 40))
                            .foregroundColor(.blue)
                        Text("Tap to Speak")
                            .font(.caption)
                            .foregroundColor(.primary)
                    }
                    .frame(width: 100, height: 100)
                    .background(Color.blue.opacity(0.1))
                    .cornerRadius(50)
                }
            }

            if !voiceInput.transcribedText.isEmpty {
                // Three lines, newest words kept. Unbounded, this text asks for as
                // much height as the whole dictation needs (about a thousand points
                // for two minutes of speech), which it takes from the message list
                // above. On the Mac it also stays after sending: nothing clears it
                // until the next recording.
                Text(voiceInput.transcribedText)
                    .font(.body)
                    .foregroundColor(.secondary)
                    .lineLimit(3)
                    .truncationMode(.head)
                    .padding()
            }
        }
    }
}

// MARK: - Text Input View

struct ConversationTextInputView: View {
    @Binding var text: String
    var placeholder: String = "Type your message..."
    let onSend: () -> Void

    var body: some View {
        let _ = RenderLoopDetector.shared.recordRender()
        HStack {
            TextField(placeholder, text: $text, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(1...5)
                #if os(macOS)
                .onKeyPress(.return, phases: .down) { press in
                    // Shift+Return inserts newline (let default behavior handle it)
                    if press.modifiers.contains(.shift) {
                        return .ignored
                    }
                    // Return sends the prompt
                    if !text.isEmpty {
                        onSend()
                        return .handled
                    }
                    return .ignored
                }
                #endif

            Button(action: {
                onSend()
            }) {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 32))
                    .foregroundColor(text.isEmpty ? .gray : .blue)
            }
            .disabled(text.isEmpty)
        }
        .padding(.horizontal)
    }
}

// MARK: - Ghost Mode Toggle

/// Composer control that switches the input into "ghost prompt" mode. When on,
/// the text being sent is a *task description* — the backend forks the session
/// to author the effective prompt and injects it (tmux-untethered-5hw).
struct GhostModeToggle: View {
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            HStack(spacing: 6) {
                Image(systemName: isOn ? "theatermasks.fill" : "theatermasks")
                    .foregroundColor(isOn ? .purple : .secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Ghost task")
                        .font(.caption)
                        .fontWeight(.medium)
                    Text(isOn
                         ? "Input is a task; the agent writes & runs the prompt"
                         : "Have the agent author a clean prompt for a task")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        // Two lines at most, and NOT a vertically fixed size. On the Mac
                        // a window's minimum height is its content's height at its
                        // minimum width. Fixed vertically, this caption wrapped to a
                        // word per line there and reported about 500 points, which made
                        // the window's minimum height taller than a laptop screen
                        // whenever a resumed Claude session was open, and pushed the
                        // microphone button below the bottom of the screen.
                        .lineLimit(2)
                }
            }
        }
        .toggleStyle(.switch)
        .tint(.purple)
        .accessibilityIdentifier("ghostModeToggle")
    }
}

/// Warning banner shown when an `is_complete:false` / `end_of_file:false`
/// resubscribe chain stalls — the server's cursor is not advancing, typically
/// because a single message exceeds the per-window byte budget. The chain has
/// been aborted; older history above `cursor` is not loading automatically.
/// Informational only — the user may dismiss or manually trigger a reload.
struct StalledChainBanner: View {
    let cursor: Int64
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.yellow)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Text("Some earlier messages could not load")
                    .font(.subheadline)
                    .fontWeight(.semibold)
                Text("A message in this conversation is too large to load automatically. Older history may be incomplete.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    // Bounded rather than vertically fixed, for the same reason as the
                    // caption in GhostModeToggle: a fixed vertical size at the window's
                    // minimum width inflates the window's minimum height.
                    .lineLimit(4)
            }

            Spacer(minLength: 0)

            Button(action: onDismiss) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss warning")
            .accessibilityIdentifier("stalledChainBannerDismiss")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color.yellow.opacity(0.12))
        .overlay(
            Rectangle()
                .frame(height: 1)
                .foregroundColor(Color.yellow.opacity(0.4)),
            alignment: .bottom
        )
        .accessibilityIdentifier("stalledChainBanner")
    }
}

/// Warning banner shown when the backend reports a pruned gap for the session
/// currently on screen. Informational only — the user decides how to respond
/// (dismiss and keep browsing, or trigger a reload elsewhere in the app).
struct PrunedGapBanner: View {
    let gap: SessionHistoryPayload.Gap
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.orange)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Text("Earlier messages unavailable")
                    .font(.subheadline)
                    .fontWeight(.semibold)
                Text("The server no longer has the earlier part of this conversation. Local history for this session may be incomplete.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    // Bounded rather than vertically fixed, for the same reason as the
                    // caption in GhostModeToggle: a fixed vertical size at the window's
                    // minimum width inflates the window's minimum height.
                    .lineLimit(4)
            }

            Spacer(minLength: 0)

            Button(action: onDismiss) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss warning")
            .accessibilityIdentifier("prunedGapBannerDismiss")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color.orange.opacity(0.12))
        .overlay(
            Rectangle()
                .frame(height: 1)
                .foregroundColor(Color.orange.opacity(0.4)),
            alignment: .bottom
        )
        .accessibilityIdentifier("prunedGapBanner")
    }
}
