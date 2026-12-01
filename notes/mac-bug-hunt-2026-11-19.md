# Mac app bug hunt, 2026-11-19

An agent read the Mac code paths, built the app and ran its tests, looking for bugs. Ten were fixed
and are on `main`. The rest are listed here, unfixed, because each needs a decision, a real headset,
or a larger change. Nothing in this note was seen in the running app: it all comes from reading code
and from unit tests.

Confidence is in brackets. "(agent)" marks findings that came from a read-only review pass and were
not traced a second time.

## Fixed (on `main`)

| Commit | What was wrong |
|---|---|
| `e8b8aa25` | After a BlueParrott disconnect, a refused reconnect was ignored: no scan, no timer, button dead until Bluetooth or the setting was cycled. |
| `51eb8d89` | Test Connection replaced every result, including a success, with "Connection timeout" five seconds later. |
| `740f69b8` | A recent session whose timestamp had no fractional seconds was dropped from the list. |
| `db86b31c` | Every deliberate reconnect (new address, new key, driving mode's retry) cancelled its own new socket once and showed "cancelled". |
| `63a6e1b5` | Refresh Session, Compact Session and Session Info did nothing from the Session menu or the command palette. |
| `e62e5e67` | A command waiting to start hung for ever when the socket died by itself. |
| `7c48b6f6` | A recording that could not start (input device missing or switching) sent the previous prompt again. |
| `abd8e687` | Menu bar popover: Settings… and Open VoiceCode did nothing; the quick prompt's default folder was the sandbox container. |
| `da992771` | Type a server address, switch tabs, come back: the Apply button was gone and the old address stayed in use. |
| `0df955ca` | New Session's "Create Git Worktree" switch was ignored on the Mac. |

Also on `main` from the same day, found separately: the conversation did not follow a new message
when older ones were pruned in the same save (`6cd18aca`).

Tests weaker than "fails without the fix": the Settings… button has no automated test; Open
VoiceCode is tested up to the window choice, not the click; the Apply button and worktree switch
are tested through new helper functions.

## Not fixed

On 2026-11-20 a second pass went through every item below and made sure the in-app log says when it
happens. Nothing was fixed and no behaviour changed. Under each item, **Log:** gives the category
in square brackets and the text to search the shared log for. "Already there" means the line existed
before this pass. Lines marked ⚠️ are the ones written only when the problem actually occurs.

None of these lines has been seen from the running app: they are covered by unit tests
(`MacTriageLoggingTests`) or are plain log calls on a branch that already existed.

### Menus and windows

- **⌘K is bound twice** [high]: Command Palette (`VoiceCodeApp.swift`) and Cancel Prompt in the
  conversation toolbar (`ConversationView.swift`). Which wins was not observed.
  - **Log:** press ⌘K and see which of two lines appears: `[Menu] Menu: Command Palette fired` or
    `[ConversationView] Toolbar: Cancel Prompt fired`. That answers which one wins.
- **⌘N is probably bound twice** [medium]: Session ▸ New Session and the File ▸ New Window that
  `WindowGroup` adds. A second window would connect a second time.
  - **Log:** `[Menu] Menu: Session ▸ New Session fired` when the menu item wins. If a window opens
    instead: `[RootView] ⚠️ RootView appeared in a second main window`.
  - Correction: a second window does not open a second connection. Both windows use the one client,
    and its `connect()` logs `connect() called but WebSocket is running, skipping`. What the second
    window does take is the recent-sessions callback, so the first window's list stops updating.
- **Command palette "run command" does nothing** [high]: it posts `.executeCommand`, which nothing receives.
  - **Log:** `[RootView] ⚠️ Command palette: run command '<id>' posted .executeCommand, which nothing observes`.
- **Sidebar Commands rows are not clickable** [high]: `CommandSidebarRow` has no action.
  - **Log:** `[SessionSidebar] ⚠️ Sidebar command row '<id>' clicked: these rows have no action`.
    This is a click recorder added beside the row. Whether a sidebar list passes the click to it was
    not checked in the running app; if the line never appears after a click, that is why.
- **Focus Sidebar / Focus Conversation (⌘1, ⌘2) do not move focus** [high].
  - **Log:** `[RootView] Focus Sidebar (⌘1): sidebar shown … keyboard focus is NOT moved` and
    `[RootView] Focus Conversation (⌘2): received and ignored`.
- **Option+Space push-to-talk records but never sends** [medium]: `PushToTalkModifier.swift`.
  - **Log:** `[PushToTalk] Option+Space down` then `[PushToTalk] ⚠️ Option+Space up: recording stopped
    with a transcript of length=N … does NOT send it`. Also `[HeadsetRemote] ⚠️ Session: microphone
    opened while state=idle`, because this recording is outside the session machine.
- **No rename or delete for a session in the Mac sidebar** [high; missing, not broken].
  - **Log:** cannot be logged. There is no code to run, so nothing happens that could write a line.

### Menu bar quick prompt

- **It always ends in "Error: Request timed out" after 120 seconds** [high]: the client waits for a
  `response` message the backend never sends. The prompt is delivered and the agent runs. Needs a
  decision on what "done" means there.
  - **Log:** already there: `[VoiceCodeClient] ⏰ [VoiceCodeClient] Quick prompt timed out: <id>`. The
    line now also gives the session the prompt went to and whether the app was connected.
- **The mic button reads the transcript at the moment of stop**, so it can miss the last words [medium].
  - **Log:** `[MenuBar] Mic stopped: took the transcript as it stood (length=N, recognizer's final
    result already in=false)`, and when words really were lost, `[MenuBar] ⚠️ The recognizer's final
    transcript has length=M but the quick prompt took length=N`.

### Headset and audio (agent)

All `Session:` and `Headset:` lines are in category `[HeadsetRemote]`. Every state change of the
session machine is now logged as `Session: <old> → <new> on <event> (source=…)`.

- **"Auto-send on recording stop" is ignored on the Mac** [high]: the setting is read only in the iOS code.
  - **Log:** `⚠️ Session: 'Auto-send on recording stop' is OFF (headsetAutoSend=false) but the Mac does
    not read it: sending anyway`, each time a prompt goes out with the setting off.
- **The keep-alive tone starts with headset control off and never stops** [high on mechanism]: one
  click on the on-screen mic is enough. Left alone because three tests from `252db0d1` assert the
  current behaviour.
  - **Log:** `⚠️ Headset: keep-alive started with headset control OFF (isActive=false, …)`.
- **Speech that starts while a prompt is being sent is never registered** [high, from the reducer]:
  `.ttsStarted` is handled only in `.idle` and `.awaitingResponse`. Driving mode reading held replies
  when the microphone closes hits this routinely; the next press then does not stop the reply.
  - **Log:** `⚠️ Session: speech started in state=finalizing and is NOT tracked`. The press that then
    fails to stop it logs `⚠️ Session: this press arrived while speech is playing but state=…, not speaking`.
- **Turning BlueParrott off mid-recording leaves the microphone open** [high]. Leaving driving mode
  mid-recording goes this way, and the stuck-gate check does not cover it.
  - **Log:** `⚠️ Headset: BlueParrott turned off mid-recording (state=recording, micOpen=true, …)`.
    From driving mode: `[DrivingMode] ⚠️ exiting mid-recording (micOpen=…, headsetState=…)`, and the
    `[DrivingMode] exited (…)` line now carries the same values.
- **The retry for an unusable input format never runs** [high]: `restartCapture()` returns early.
  - **Log:** already there, as a sequence: `[VoiceInput] ❌ VoiceInput: input format is not usable
    (0.0Hz/0ch)`, then `Session: captureGrace — route cold (0 buffers) → restart 1/2`, then
    `[VoiceInput] VoiceInput: restartCapture ignored — no active capture`. The last line now adds the
    input device and says the retry does nothing.
- **A late callback from the previous recognition can stop the new recording** [medium].
  - **Log:** `[VoiceInput] ⚠️ VoiceInput: recognition #N ended after recording #M had started, and
    its callback called stopRecording()`.
- **A press of about 0.30 to 0.35 seconds during a reply can send stale text and leave the mic open** [medium-low].
  - **Log:** `[VoiceInput] ⚠️ VoiceInput: stopRecording arrived while the start is still waiting for
    speech to stop`, then `[VoiceInput] ⚠️ VoiceInput: opening the microphone for a recording that was
    already stopped (the start waited Nms …)`, then `⚠️ Session: microphone opened while state=…`.
    The stale text shows as `⚠️ Session: text (length=N) from a capture that delivered no audio`.
- **Presses while a prompt is being sent are dropped silently**, including a hold-to-talk [high].
  - **Log:** `⚠️ Session: press dropped: tap from blueParrottBLE in state=finalizing (…)`. Same line
    for `holdStarted`, `doubleTap`, and a release with no recording (`press dropped: holdEnded`).
- **No audio device change is observed anywhere** [high]: a device lost mid-recording leaves LISTENING showing.
  - **Log:** `[VoiceInput] ⚠️ VoiceInput: audio device configuration changed (isRecording=true,
    engineRunning=false, buffers so far=N, input now=…)`. It relies on macOS telling the audio
    engine about the change; not checked with a real device being unplugged.
- **The system output is left on the built-in speakers** after captures and not restored on quit [high].
  - **Log:** already there for the move: `Headset: routed output off the headset for capture`. Added:
    `Session: capture stopped; system output stays on the built-in device (moved off <device>)` and,
    at quit, `⚠️ Headset: quitting with the system output still moved to the built-in device`.
- **App Mode on the BlueParrott is assumed on and never written** [medium; needs the headset].
  - **Log:** already there on every connect: `[BlueParrottBLE] BlueParrottBLE: App Mode
    characteristic = '…' — hardware truth`. Added: `⚠️ BlueParrottBLE: the headset is NOT in App Mode`
    when that value is not `sdk`, and at the end of each connection `BlueParrottBLE: connection ended
    after Ns with N button notification(s)`.
- **Keep-alive does not follow BlueParrott connect or disconnect** [medium].
  - **Log:** `Headset: BlueParrott connected=true|false; keep-alive playing=… is NOT re-evaluated on
    this change`.
- **A session change keeps queued replies that nothing then starts** [medium].
  - **Log:** `[VoiceOutput] ⚠️ N queued reply(ies) left waiting with nothing being read after a
    session change to <id>`.

### Connection (agent)

All in category `[VoiceCodeClient]` unless shown.

- **"Connected" can stay showing with no socket** [medium]: a late `hello` can land after a failure.
  - **Log:** `⚠️ [VoiceCodeClient] isConnected set to true with NO socket (a hello handled after its
    socket was gone; …)`, normally followed by `DROPPED outgoing connect`.
  - Traced, and probably not reachable as described: a socket's `hello` is always handled before
    that same socket's failure, because of the order the two are queued in. No sequence was found
    that produces it. The line is there in case one exists. If it does happen it is worse than
    stated: the `hello` handler also cancels the retry timer, so nothing would reconnect.
- **A half-open connection is not detected** [medium]: pings are sent, pongs never checked.
  - **Log:** `⚠️ [VoiceCodeClient] no pong in the 30s since the last keepalive ping (N interval(s) in
    a row, pings sent=…, pongs received=…)`. Written for the first three silent intervals and then
    every tenth. `🏓 … pong received again after N keepalive interval(s)` when it recovers.
- **~~After 20 failed attempts the app stays offline until activated~~** — FIXED 2026-11-30:
  retries no longer stop (Mac interval capped at 10s), and waking from sleep retries at once.
  - **Log:** `⚠️ [VoiceCodeClient] Still offline after 20 attempts; retrying every ~10s …` once per
    outage; after that the routine per-attempt lines are written for one attempt in ten.
- **A command started while already disconnected still hangs** [high]: only the socket-death case was fixed.
  - **Log:** `⚠️ [VoiceCodeClient] execute_command <id> started with no socket (…)`.
- **A message sent with no socket is dropped silently** and still removes the session from the priority queue.
  - **Log:** `⚠️ [VoiceCodeClient] DROPPED outgoing <type and ids> — no socket (…)`. For a prompt it
    goes on: `It was a prompt for session <id>, which was still recorded as sent`. Keepalive pings
    are left out so an outage does not fill the log.
- **Two reply-ordering races** in `SessionSyncManager.swift` that can skip speaking a reply or
  delete one that just arrived [low-medium].
  - **Log:** for a reply not read: `[SessionSync] 🔈 session <id>: N new assistant message(s), E to
    read; NOT read: …` gives the reason for each (below the live boundary, boundary not set yet,
    already announced), and `[SessionSync] ⚠️ N reply(ies) for session <id> NOT read: it was the
    active session when they arrived and is not now`. For a reply deleted: already there,
    `[SessionSync] 🔁 Reset cursor for <id>: had=…, server next_offset=…` then `🧹 Purged N messages
    at-or-above offset`.
  - The earlier pass did not say which two races it meant. These lines cover every place in that
    file where a new reply is turned away from speech or a stored message is deleted.

### Persistence and settings (agent)

- **Any error loading the store deletes the database** [high that the code does this]:
  `PersistenceController.swift`, and it leaves the `-wal` and `-shm` files behind.
  - **Log:** already there: `[Persistence] CoreData failed to load: …` then `Attempting to recover by
    deleting corrupt store...`. Added: `[Persistence] ⚠️ Store load error domain=… code=… — the store
    will be DELETED`, with the size of the store, `-wal` and `-shm` files before and after.
  - These lines are written before the log file is opened, so they are in the in-app log and Share
    Logs for that launch but not in `untethered.log` on disk.
- **Server address, port and system prompt save half a second after the last keystroke**, so an
  address that was typed but not applied is still used at the next launch [high; low severity].
  - **Log:** `[AppSettings] Saved typed server address '…' (0.5s after the last keystroke, not on
    Apply)`. An applied address is followed by `Updating server URL from … to …`; a typed-only one
    is not, and the next launch's `Connecting to WebSocket:` line shows it in use.
- **`NotificationManager.pendingResponses`** is written off the main thread and never shrinks [medium].
  - **Log:** the existing `[NotificationManager] 📬 Posted notification` line now ends
    `pendingResponses now holds N text(s), written on the main thread=false`.
- **Every background save is merged into the view context twice** [medium].
  - **Log:** one line per launch, `[Persistence] View context merges every background save twice`.
    It cannot be logged each time: a save happens for every message, and that would empty the log
    of everything else.
- Smaller: the key prompt says keys start with `voice-code-` while validation wants `untethered-`;
  pasted keys are not trimmed; `notifyOnResponse` is never read; the Mac has no app group, so
  shared-defaults calls fail and log on every connect; the log records full prompt text, now written
  to disk on the Mac; the Headset tab shows its status and mute warning only for headset control,
  not for BlueParrott alone.
  - **Key prompt text:** not real on the Mac. Mac Settings says `untethered-`. The `voice-code-`
    wording is in three views only the iPhone shows. **Log** for any rejected key: `[APIKey] API key
    rejected …`.
  - **Pasted keys not trimmed. Log:** `[APIKey] API key rejected in Mac Settings: length=44 (want
    43), …, surrounding whitespace=true, valid once trimmed=true`. No part of the key is logged.
  - **`notifyOnResponse`. Log:** `[AppSettings] notifyOnResponse set to … Nothing reads this setting`.
  - **No app group:** cannot be logged from the app. The failures are written by macOS to the system
    console, not to this log. The Mac entitlements file confirms there is no app group.
  - **Full prompt text in the log:** this pass added none; new lines give lengths and ids. The
    existing lines that carry text are `Full message:` (`VoiceCodeClient.sendPrompt`),
    `recognition finalized, text=` (`VoiceInputManager`), `Speech STARTED:` (first 50 characters,
    `VoiceOutputManager`) and `First session JSON:` (`RootView`).
  - **Headset tab status:** cannot be logged, it is what a screen shows. The facts it leaves out are
    in the log as `[BlueParrottBLE]` connection lines.

### Found during the logging pass, also not fixed

- ⌘., ⌘I and ⌘R are each bound twice as well (menu and conversation toolbar). Both bindings do the
  same thing, so nothing visible goes wrong.
- The ping and pong counters are never reset. After one lost pong (a ping in flight when the
  socket dies) the two stay one apart for good, and Refresh Session, which waits for "as many pongs
  as pings", can then wait out its timeout each time. The counts are in the missed-pong line above.
- A second window (File ▸ New Window) takes the recent-sessions callback from the first.

## What was run

- Mac unit tests on `main` with all of the day's work merged: 2,021 run, 0 failures, 1 skipped.
- Eight of the new tests were run with their fix disabled, and all eight failed.

- After the logging pass (2026-11-20): Mac unit tests 2,052 run, 0 failures, 1 skipped (the 2,021
  above plus 31 in `MacTriageLoggingTests`). The iPhone app and its tests were built for the
  simulator, not run.

Not run: the real app (nothing here was clicked), the Mac UI tests, the iPhone build and tests
(shared files changed: `VoiceCodeApp.swift`, `VoiceCodeClient.swift`, `VoiceInputManager.swift`,
`RecentSession.swift`, `AppSettings.swift`), any real headset, microphone or backend connection.

`WindowGroup` now has an id, which may change the name the main window's saved frame is stored
under: the window could open at its default size once.
