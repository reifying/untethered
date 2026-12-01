# Makefile for voice-code project
# iOS and Backend targets

# iOS Configuration
SCHEME := VoiceCode
SIMULATOR_NAME := iPhone 16 Pro
SIMULATOR_OS := 18.6
DESTINATION := 'platform=iOS Simulator,name=$(SIMULATOR_NAME),OS=$(SIMULATOR_OS)'
IOS_DIR := ios
BACKEND_DIR := backend
WRAP := ./scripts/wrap-command

.PHONY: help test test-verbose test-quiet test-class test-method test-ui test-ui-crash test-ui-autoscroll build clean setup-simulator deploy-device deploy-iphone15 deploy-iphone14 deploy-device-old generate-project show-destinations check-sdk xcode-add-files list-simulators
.PHONY: backend-test backend-test-manual-startup backend-test-manual-protocol backend-test-manual-watcher-new backend-test-manual-prompt-new backend-test-manual-prompt-resume backend-test-manual-broadcast backend-test-manual-errors backend-test-manual-real-data backend-test-manual-resources backend-test-manual-free backend-test-manual-all backend-clean backend-run backend-stop backend-stop-all backend-restart backend-nrepl backend-nrepl-stop recipe-sync tmux-clean
.PHONY: bump-build bump-build-simple archive export-ipa upload-testflight deploy-testflight
.PHONY: build-mac test-mac test-mac-class test-mac-method test-mac-ui test-mac-ui-settings run-mac run-mac-only mac-sign-check clean-mac list-schemes
.PHONY: release-mac release-mac-build release-mac-notarize release-mac-package
.PHONY: rn-deps rn-watch rn-test rn-test-watch rn-release rn-repl rn-clean

# Default target
help:
	@echo "Available targets:"
	@echo ""
	@echo "iOS targets:"
	@echo "  generate-project  - Generate Xcode project from project.yml (XcodeGen)"
	@echo "  test              - Run all iOS tests with standard output"
	@echo "  test-verbose      - Run all iOS tests with detailed output"
	@echo "  test-quiet        - Run all iOS tests with minimal output"
	@echo "  test-class        - Run specific test class (usage: make test-class CLASS=TestClassName)"
	@echo "  test-method       - Run specific test method (usage: make test-method CLASS=TestClassName METHOD=test_method_name)"
	@echo "  test-ui           - Run all UI tests"
	@echo "  test-ui-crash     - Run crash reproduction UI tests only"
	@echo "  test-integration  - Run integration test with real backend (requires backend + sessions)"
	@echo "  build             - Build the iOS project (auto-generates project first)"
	@echo "  clean             - Clean iOS build artifacts"
	@echo "  setup-simulator   - Create and boot simulator: $(SIMULATOR_NAME)"
	@echo "  deploy-device     - Build and install to connected iPhone (fast deployment)"
	@echo "  deploy-iphone15   - Build and install to Travis's iPhone 15 Pro (hardcoded UDID)"
	@echo "  deploy-iphone14   - Build and install to Travis's older iPhone 14 (hardcoded UDID)"
	@echo "  deploy-device-old - Alias for deploy-iphone14"
	@echo ""
	@echo "macOS targets:"
	@echo "  build-mac         - Build the macOS project"
	@echo "  run-mac           - Build and run the macOS app"
	@echo "  run-mac-only      - Run the already-built macOS app (no rebuild)"
	@echo "  mac-sign-check    - Show whether the built macOS app has a stable signature (permissions survive rebuilds)"
	@echo "  test-mac          - Run macOS unit tests"
	@echo "  test-mac-ui       - Run macOS UI tests"
	@echo "  test-mac-ui-settings - Run Settings dialog UI test with screenshots"
	@echo "  clean-mac         - Clean macOS build artifacts"
	@echo ""
	@echo "macOS release (distribution):"
	@echo "  release-mac       - Complete release: build → notarize → package"
	@echo "  release-mac-build - Build and sign with Developer ID only"
	@echo "  release-mac-notarize - Notarize existing build"
	@echo "  release-mac-package  - Create distribution zip"
	@echo ""
	@echo "Backend server management:"
	@echo "  backend-run       - Start the backend server"
	@echo "  backend-stop      - Stop the backend server (Makefile-started instance only)"
	@echo "  backend-stop-all  - Stop ALL backend servers (including manually started instances)"
	@echo "  backend-restart   - Restart the backend server"
	@echo "  backend-nrepl     - Start nREPL server (usage: make backend-nrepl [PORT=7888])"
	@echo "  backend-nrepl-stop - Stop nREPL server"
	@echo ""
	@echo "Backend testing:"
	@echo "  backend-test                      - Run automated backend tests (FREE)"
	@echo ""
	@echo "Backend manual tests (individual):"
	@echo "  backend-test-manual-startup       - Test 3: Backend startup (FREE)"
	@echo "  backend-test-manual-protocol      - Test 4: WebSocket protocol (FREE)"
	@echo "  backend-test-manual-watcher-new   - Test 5: Filesystem watcher (COSTS MONEY)"
	@echo "  backend-test-manual-prompt-new    - Test 6: Prompt new session (COSTS MONEY)"
	@echo "  backend-test-manual-prompt-resume - Test 7: Prompt resume session (COSTS MONEY)"
	@echo "  backend-test-manual-broadcast     - Test 8: Multi-client broadcast (FREE)"
	@echo "  backend-test-manual-errors        - Test 9: Error handling (FREE)"
	@echo "  backend-test-manual-real-data     - Test 10: Real data validation with 700+ sessions (FREE)"
	@echo "  backend-test-manual-resources     - Test 11: Resources integration (FREE)"
	@echo ""
	@echo "Backend manual test suites:"
	@echo "  backend-test-manual-free          - Run all FREE manual tests"
	@echo "  backend-test-manual-all           - Run ALL manual tests (COSTS MONEY)"
	@echo ""
	@echo "Recipe Management:"
	@echo "  recipe-sync       - Regenerate recipe markdown from recipes.clj (always run before committing recipe changes)"
	@echo ""
	@echo "Utility:"
	@echo "  backend-clean     - Remove backend test artifacts"
	@echo "  tmux-clean        - Kill all voice-code tmux windows (VC_* env vars); developer reset"
	@echo "  help              - Show this help message"
	@echo ""
	@echo "TestFlight publishing:"
	@echo "  deploy-testflight  - ⭐ Deploy new build: smart bump + archive + export + upload"
	@echo "  bump-build         - Smart bump: queries TestFlight for latest build number"
	@echo "  bump-build-simple  - Simple increment (may conflict across branches)"
	@echo "  archive            - Create iOS archive for distribution"
	@echo "  export-ipa         - Export IPA from archive"
	@echo "  upload-testflight  - Upload IPA to TestFlight"
	@echo ""
	@echo "Debugging:"
	@echo "  show-destinations  - Show available build destinations"
	@echo "  check-sdk          - Show iOS SDK version info"
	@echo ""
	@echo "React Native frontend:"
	@echo "  rn-deps            - Install frontend npm dependencies"
	@echo "  rn-watch           - Start shadow-cljs watch (dev build)"
	@echo "  rn-test            - Compile and run ClojureScript tests"
	@echo "  rn-test-watch      - Run ClojureScript tests in watch mode"
	@echo "  rn-release         - Build production ClojureScript bundle"
	@echo "  rn-repl            - Connect CLJS REPL to running app"
	@echo "  rn-clean           - Remove frontend build artifacts"
	@echo ""
	@echo "API Key Management:"
	@echo "  show-key           - Display the current API key"
	@echo "  show-key-qr        - Display API key with QR code for iOS scanning"
	@echo "  regenerate-key     - Generate a new API key (invalidates old key)"

# Ensure simulator exists and is booted
setup-simulator:
	@echo "Setting up simulator: $(SIMULATOR_NAME)"
	@xcrun simctl boot "$(SIMULATOR_NAME)" 2>/dev/null || true
	@echo "Simulator ready"

# Run tests with standard output
test: generate-project setup-simulator
	$(WRAP) bash -c "cd $(IOS_DIR) && xcodebuild test -scheme $(SCHEME) -destination $(DESTINATION)"

# Run tests with verbose output (shows all test execution details)
test-verbose: generate-project setup-simulator
	$(WRAP) bash -c "cd $(IOS_DIR) && xcodebuild test -scheme $(SCHEME) -destination $(DESTINATION) -verbose"

# Run tests with minimal output (just results)
test-quiet: generate-project setup-simulator
	@echo "Running tests..."
	@cd $(IOS_DIR) && xcodebuild test -scheme $(SCHEME) -destination $(DESTINATION) 2>&1 | grep -E "(Test Suite|Test Case.*passed|Test Case.*failed|Executed.*tests|Failing tests:)" || true
	@echo "Test run complete."

# Generate Xcode project from project.yml (XcodeGen)
generate-project:
	@echo "Generating Xcode project from project.yml..."
	cd $(IOS_DIR) && xcodegen generate
	@echo "✅ Project generated successfully"

# Build the project and compile tests
build: generate-project setup-simulator
	$(WRAP) bash -c "cd $(IOS_DIR) && xcodebuild build -scheme $(SCHEME) -destination $(DESTINATION) && xcodebuild build-for-testing -scheme $(SCHEME) -destination $(DESTINATION)"

# Clean build artifacts
clean:
	cd $(IOS_DIR) && xcodebuild clean -scheme $(SCHEME)
	rm -rf ~/Library/Developer/Xcode/DerivedData/VoiceCode-*

# Run specific test class (usage: make test-class CLASS=OptimisticUITests)
test-class: generate-project setup-simulator
ifndef CLASS
	$(error CLASS is required. Usage: make test-class CLASS=OptimisticUITests)
endif
	$(WRAP) bash -c "cd $(IOS_DIR) && xcodebuild test -scheme $(SCHEME) -destination $(DESTINATION) -only-testing:VoiceCodeTests/$(CLASS)"

# Run specific test method (usage: make test-method CLASS=OptimisticUITests METHOD=testCreateOptimisticMessage)
test-method: generate-project setup-simulator
ifndef CLASS
	$(error CLASS is required. Usage: make test-method CLASS=OptimisticUITests METHOD=test_method_name)
endif
ifndef METHOD
	$(error METHOD is required. Usage: make test-method CLASS=OptimisticUITests METHOD=test_method_name)
endif
	$(WRAP) bash -c "cd $(IOS_DIR) && xcodebuild test -scheme $(SCHEME) -destination $(DESTINATION) -only-testing:VoiceCodeTests/$(CLASS)/$(METHOD)"

# Run all UI tests
test-ui: setup-simulator
	$(WRAP) bash -c "cd $(IOS_DIR) && xcodebuild test -scheme $(SCHEME) -destination $(DESTINATION) -only-testing:VoiceCodeUITests"

# Run crash reproduction UI tests
test-ui-crash: setup-simulator
	$(WRAP) bash -c "cd $(IOS_DIR) && xcodebuild test -scheme $(SCHEME) -destination $(DESTINATION) -only-testing:VoiceCodeUITests/VoiceCodeUITests/testRapidTextInputNoCrash -only-testing:VoiceCodeUITests/VoiceCodeUITests/testTypeImmediatelyAfterViewAppearsNoCrash"

# Run autoscroll crash-guard UI test (no backend required; seeds a large session)
test-ui-autoscroll: setup-simulator
	$(WRAP) bash -c "cd $(IOS_DIR) && xcodebuild test -scheme $(SCHEME) -destination $(DESTINATION) -only-testing:VoiceCodeUITests/AutoScrollCrashUITests"

# Run simple crash test (no backend required)
test-crash-simple: setup-simulator
	$(WRAP) bash -c "cd $(IOS_DIR) && xcodebuild test -scheme $(SCHEME) -destination $(DESTINATION) -only-testing:VoiceCodeUITests/SimpleCrashTest"

# Run integration test with real backend (requires backend running and sessions)
test-integration: setup-simulator
	@echo "⚠️  This test requires:"
	@echo "   1. Backend running (make backend-run)"
	@echo "   2. At least one session exists"
	@echo ""
	$(WRAP) bash -c "cd $(IOS_DIR) && xcodebuild test -scheme $(SCHEME) -destination $(DESTINATION) -only-testing:VoiceCodeUITests/CrashReproductionTest"

# Build and install to connected iPhone (mimics Xcode's Run button)
# Override DEVICE_ID=<udid> to target a specific device when more than one is
# connected/paired (auto-picking the first match is ambiguous, and a device
# new to this Apple ID's provisioning profile must be built for by ID so
# xcodebuild registers it -allowProvisioningUpdates).
deploy-device:
	@echo "Building and deploying to connected iPhone..."
	@echo "Make sure your iPhone is connected via USB and unlocked"
	$(WRAP) bash -c "cd $(IOS_DIR) && xcodebuild build -scheme $(SCHEME) -destination '$(if $(DEVICE_ID),id=$(DEVICE_ID),generic/platform=iOS)' -allowProvisioningUpdates -allowProvisioningDeviceRegistration -derivedDataPath build CODE_SIGN_STYLE=Automatic DEVELOPMENT_TEAM=$(DEVELOPMENT_TEAM)"
	@echo "Installing to device..."
	cd $(IOS_DIR) && xcrun devicectl device install app --device $(if $(DEVICE_ID),$(DEVICE_ID),$$(xcrun devicectl list devices | grep -i "iphone" | grep -E "(connected|available)" | grep -o '[0-9A-F]\{8\}-[0-9A-F]\{4\}-[0-9A-F]\{4\}-[0-9A-F]\{4\}-[0-9A-F]\{12\}' | head -1)) build/Build/Products/Debug-iphoneos/VoiceCode.app
	@echo "✅ Deployed to iPhone! Launch the app manually."

# Both of Travis's iPhones register with devicectl under the identical
# display name "iTravis phone" (see `xcrun devicectl list devices`), so
# name-based auto-detection can't tell them apart - each gets its own
# hardcoded UDID below. Either can be paired over local network instead of
# USB; deploy-device tunnels to it either way. Update the UDIDs here if a
# phone is ever re-paired (find the new one with `xcrun devicectl list
# devices --json-output /tmp/d.json` and read hardwareProperties.udid).
IPHONE15_UDID := 00008130-000260590C0B803A
IPHONE14_UDID := 00008110-001609A21A29401E

deploy-iphone15:
	$(MAKE) deploy-device DEVICE_ID=$(IPHONE15_UDID)

deploy-iphone14:
	$(MAKE) deploy-device DEVICE_ID=$(IPHONE14_UDID)

# Kept as an alias - deploy-device-old was the original target name.
deploy-device-old: deploy-iphone14

# Backend targets

# Run regular automated tests (free, no Claude invocations)
backend-test:
	$(WRAP) bash -c "cd $(BACKEND_DIR) && clojure -M:test"

# Individual manual tests

backend-test-manual-startup:
	@echo "Running Test 3: Backend Startup & Session Discovery (FREE)"
	$(WRAP) bash -c "cd $(BACKEND_DIR) && clojure -M:manual-test -d manual_test -n voice-code.test-03-startup"

backend-test-manual-protocol:
	@echo "Running Test 4: WebSocket Protocol (FREE)"
	$(WRAP) bash -c "cd $(BACKEND_DIR) && clojure -M:manual-test -d manual_test -n voice-code.test-04-protocol"

backend-test-manual-watcher-new:
	@echo "Running Test 5: Filesystem Watcher - New Session (COSTS MONEY)"
	@echo "Press Ctrl+C to cancel or Enter to continue..."
	@read confirm
	$(WRAP) bash -c "cd $(BACKEND_DIR) && clojure -M:manual-test -d manual_test -n voice-code.test-05-watcher-new"

backend-test-manual-prompt-new:
	@echo "Running Test 6: Prompt Sending - New Session (COSTS MONEY)"
	@echo "Press Ctrl+C to cancel or Enter to continue..."
	@read confirm
	$(WRAP) bash -c "cd $(BACKEND_DIR) && clojure -M:manual-test -d manual_test -n voice-code.test-06-prompt-new"

backend-test-manual-prompt-resume:
	@echo "Running Test 7: Prompt Sending - Resume Session (COSTS MONEY)"
	@echo "Press Ctrl+C to cancel or Enter to continue..."
	@read confirm
	$(WRAP) bash -c "cd $(BACKEND_DIR) && clojure -M:manual-test -d manual_test -n voice-code.test-07-prompt-resume"

backend-test-manual-broadcast:
	@echo "Running Test 8: Multi-Client Broadcast (FREE)"
	$(WRAP) bash -c "cd $(BACKEND_DIR) && clojure -M:manual-test -d manual_test -n voice-code.test-08-broadcast"

backend-test-manual-errors:
	@echo "Running Test 9: Error Handling (FREE)"
	$(WRAP) bash -c "cd $(BACKEND_DIR) && clojure -M:manual-test -d manual_test -n voice-code.test-09-errors"

backend-test-manual-real-data:
	@echo "Running Test 10: Real Data Validation with 700+ sessions (FREE)"
	$(WRAP) bash -c "cd $(BACKEND_DIR) && clojure -M:manual-test -d manual_test -n voice-code.test-10-real-data-validation"

backend-test-manual-resources:
	@echo "Running Test 11: Resources Integration (FREE)"
	$(WRAP) bash -c "cd $(BACKEND_DIR) && clojure -M:manual-test -d manual_test -n voice-code.test-resources-integration"

# Run all free manual tests
backend-test-manual-free:
	@echo "Running all FREE manual tests (no Claude invocations)..."
	$(WRAP) bash -c "cd $(BACKEND_DIR) && clojure -M:manual-test -d manual_test -r 'voice-code\.(test-(0[3489]|10)-.*|test-resources-integration)'"

# Run ALL manual tests (including paid)
backend-test-manual-all:
	@echo "WARNING: This will run tests that invoke Claude CLI and cost money!"
	@echo "Tests 5, 6, 7 will make Claude API calls."
	@echo "Press Ctrl+C to cancel or Enter to continue..."
	@read confirm
	$(WRAP) bash -c "cd $(BACKEND_DIR) && clojure -M:manual-test -d manual_test"

# Clean up test artifacts
backend-clean:
	cd $(BACKEND_DIR) && rm -f server.log
	cd $(BACKEND_DIR) && rm -f **/test-*.jsonl

# Kill all voice-code tmux windows (developer reset).
# Enumerates every tmux session, finds windows whose VC_SESSION_UUID_* env var
# is set, kills those windows, then kills any session whose only surviving
# window is the _holder placeholder.
tmux-clean:
	@echo "Cleaning up voice-code tmux windows..."
	@tmux list-sessions -F "#{session_name}" 2>/dev/null | while read session; do \
		tmux show-environment -t "=$$session" 2>/dev/null | grep -q "^VC_SESSION_UUID_" || continue; \
		tmux list-windows -t "=$$session" -F "#{window_name}" 2>/dev/null | grep -v "^_holder$$" | grep -v "^tile$$" | while read window; do \
			suffix=$$(echo "$$window" | tr '-' '_'); \
			if tmux show-environment -t "=$$session" 2>/dev/null | grep -q "^VC_SESSION_UUID_$$suffix="; then \
				echo "  Killing window: $$session:$$window"; \
				tmux kill-window -t "=$$session:=$$window" 2>/dev/null || true; \
			fi; \
		done; \
		remaining=$$(tmux list-windows -t "=$$session" -F "#{window_name}" 2>/dev/null | grep -c '.'); \
		holder_only=$$(tmux list-windows -t "=$$session" -F "#{window_name}" 2>/dev/null | grep -v "^_holder$$" | grep -c '.'); \
		if [ "$$holder_only" -eq 0 ] && [ "$$remaining" -ge 1 ]; then \
			echo "  Killing session (only _holder remains): $$session"; \
			tmux kill-session -t "=$$session" 2>/dev/null || true; \
		fi; \
	done
	@echo "tmux-clean complete"

# Backend server management
# Note: Uses PID file to track Makefile-started instance (typically port 8080)
#       Manually started instances (e.g., port 9999 for remote work) are not managed
backend-run:
	@echo "Starting voice-code backend server..."
	@cd $(BACKEND_DIR) && ./start-server.sh

backend-stop:
	@if [ -f $(BACKEND_DIR)/.backend-pid ]; then \
		echo "Stopping voice-code backend server (PID: $$(cat $(BACKEND_DIR)/.backend-pid))..."; \
		kill $$(cat $(BACKEND_DIR)/.backend-pid) 2>/dev/null || echo "Process already stopped"; \
		rm -f $(BACKEND_DIR)/.backend-pid; \
		echo "Backend server stopped"; \
	else \
		echo "No backend server running (no PID file found)"; \
	fi

backend-stop-all:
	@echo "Stopping ALL voice-code backend servers..."
	@pkill -f "clojure.*voice-code.*server" || echo "No servers running"
	@rm -f $(BACKEND_DIR)/.backend-pid

backend-restart: backend-stop
	@echo "Waiting for server to stop..."
	@sleep 2
	@echo "Starting voice-code backend server..."
	@$(MAKE) backend-run

# nREPL server management
# Default port is 7888, can be overridden with PORT=<number>
PORT ?= 7888

backend-nrepl:
	@echo "Starting nREPL server on port $(PORT)..."
	@cd $(BACKEND_DIR) && clojure -M:nrepl -p $(PORT) &
	@echo "$$!" > $(BACKEND_DIR)/.nrepl-pid
	@echo "nREPL server started on port $(PORT) (PID: $$(cat $(BACKEND_DIR)/.nrepl-pid))"
	@echo "Port file: $(BACKEND_DIR)/.nrepl-port"

backend-nrepl-stop:
	@if [ -f $(BACKEND_DIR)/.nrepl-pid ]; then \
		echo "Stopping nREPL server (PID: $$(cat $(BACKEND_DIR)/.nrepl-pid))..."; \
		kill $$(cat $(BACKEND_DIR)/.nrepl-pid) 2>/dev/null || echo "Process already stopped"; \
		rm -f $(BACKEND_DIR)/.nrepl-pid; \
		rm -f $(BACKEND_DIR)/.nrepl-port; \
		echo "nREPL server stopped"; \
	else \
		echo "No nREPL server running (no PID file found)"; \
	fi

# TestFlight Publishing
# Requires: App Store Connect API keys set in environment (.envrc)
# See: docs/testflight-deployment-setup.md

# Increment build number (queries TestFlight for latest to avoid conflicts)
bump-build:
	@echo "Smart build number bump (queries TestFlight)..."
	@$(WRAP) ./scripts/smart-bump-build.sh

# Simple increment (legacy, may cause conflicts on different branches)
bump-build-simple:
	@echo "Incrementing build number (simple)..."
	@cd $(IOS_DIR) && xcrun agvtool next-version -all
	@echo "\nNew build number:"
	@cd $(IOS_DIR) && xcrun agvtool what-version

# Create archive
archive:
	@echo "Creating archive build..."
	$(WRAP) ./scripts/publish-testflight.sh archive

# Export IPA from archive
export-ipa:
	@echo "Exporting IPA..."
	$(WRAP) ./scripts/publish-testflight.sh export

# Upload to TestFlight
upload-testflight:
	@echo "Uploading to TestFlight..."
	$(WRAP) ./scripts/publish-testflight.sh upload

# Complete publish workflow: archive -> export -> upload
publish-testflight:
	@echo "Starting complete TestFlight publish workflow..."
	$(WRAP) ./scripts/publish-testflight.sh publish

# Deploy new build: smart bump -> archive -> export -> upload
deploy-testflight: generate-project
	@echo "Deploying new build to TestFlight..."
	@$(MAKE) bump-build
	@$(WRAP) ./scripts/publish-testflight.sh publish
	@echo "✅ Deployment complete! Check App Store Connect in ~15 minutes."

# Debug target to show available destinations
show-destinations: generate-project
	@cd $(IOS_DIR) && xcodebuild -project VoiceCode.xcodeproj -scheme $(SCHEME) -showdestinations

# Debug target to check SDK info
check-sdk:
	@xcodebuild -version -sdk iphoneos

# API Key Management
show-key:
	@cd $(BACKEND_DIR) && clojure -M -e "(require '[voice-code.auth :as auth]) (if-let [key (auth/read-api-key)] (println (str \"API Key: \" key)) (println \"No API key found. Start the backend to generate one.\"))"

show-key-qr:
	@cd $(BACKEND_DIR) && clojure -M -e "(require '[voice-code.qr :as qr]) (qr/display-api-key true)"

regenerate-key:
	@echo "WARNING: This will invalidate your current API key."
	@echo "You will need to re-pair your iOS device."
	@read -p "Continue? [y/N] " confirm && [ "$$confirm" = "y" ] || exit 1
	@rm -f ~/.voice-code/api-key
	@cd $(BACKEND_DIR) && clojure -M -e "(require '[voice-code.auth :as auth]) (auth/ensure-key-file!) (println \"New API key generated. Run 'make show-key' to display.\")"

# macOS targets

# Signing identity for the macOS debug build (build-mac, run-mac). Empty (the default)
# leaves the project's ad-hoc "Sign to Run Locally" signing, whose identity is the hash of
# the binary: every rebuild looks like a new app to macOS, so it asks for the microphone,
# speech recognition and notification permissions again. A named identity (an Apple
# Development certificate, or a self-signed Code Signing certificate from Keychain Access)
# keeps the identity — bundle ID + certificate — the same across builds, so grants stick.
# Usage: make run-mac MAC_SIGN_IDENTITY="Apple Development: Your Name (TEAMID)"
# List what is installed: security find-identity -v -p codesigning
# Hardened runtime is turned off for these local builds (as ad-hoc signing already does):
# its library validation refuses the debug dylib when the certificate has no team ID.
# Check which kind the built app has: make mac-sign-check
MAC_SIGN_IDENTITY ?=
MAC_SIGN_ARGS := $(if $(MAC_SIGN_IDENTITY),CODE_SIGN_STYLE=Manual ENABLE_HARDENED_RUNTIME=NO CODE_SIGN_IDENTITY='$(MAC_SIGN_IDENTITY)' $(if $(DEVELOPMENT_TEAM),DEVELOPMENT_TEAM=$(DEVELOPMENT_TEAM)))
MAC_APP := $(IOS_DIR)/build/Build/Products/Debug/VoiceCodeMac.app
# Extra xcodebuild arguments for the build-mac and test-mac* targets. Empty by default.
# To keep build products inside this checkout (several worktrees building at once):
#   make test-mac MAC_XCODE_ARGS="-derivedDataPath build"
MAC_XCODE_ARGS ?=

# Build the macOS project
build-mac: generate-project
	$(WRAP) bash -c "cd $(IOS_DIR) && xcodebuild build -scheme VoiceCodeMac -destination 'platform=macOS' $(MAC_XCODE_ARGS) $(MAC_SIGN_ARGS)"

# Run macOS unit tests
test-mac: generate-project
	$(WRAP) bash -c "cd $(IOS_DIR) && xcodebuild test -scheme VoiceCodeMac -destination 'platform=macOS' $(MAC_XCODE_ARGS)"

# Run specific macOS unit test class (usage: make test-mac-class CLASS=MacSettingsViewTests)
test-mac-class: generate-project
ifndef CLASS
	$(error CLASS is required. Usage: make test-mac-class CLASS=MacSettingsViewTests)
endif
	$(WRAP) bash -c "cd $(IOS_DIR) && xcodebuild test -scheme VoiceCodeMac -destination 'platform=macOS' $(MAC_XCODE_ARGS) -only-testing:VoiceCodeMacTests/$(CLASS)"

# Run a specific macOS unit test method (usage: make test-mac-method CLASS=Foo METHOD=testBar)
test-mac-method: generate-project
ifndef CLASS
	$(error CLASS is required. Usage: make test-mac-method CLASS=HeadsetRemoteCommandManagerMacTests METHOD=testX)
endif
ifndef METHOD
	$(error METHOD is required. Usage: make test-mac-method CLASS=HeadsetRemoteCommandManagerMacTests METHOD=testX)
endif
	$(WRAP) bash -c "cd $(IOS_DIR) && xcodebuild test -scheme VoiceCodeMac -destination 'platform=macOS' $(MAC_XCODE_ARGS) -only-testing:VoiceCodeMacTests/$(CLASS)/$(METHOD)"

# Run macOS UI tests
test-mac-ui: generate-project
	$(WRAP) bash -c "cd $(IOS_DIR) && xcodebuild test -scheme VoiceCodeMac -destination 'platform=macOS' $(MAC_XCODE_ARGS) -only-testing:VoiceCodeMacUITests"

# Run specific macOS UI test
test-mac-ui-settings: generate-project
	$(WRAP) bash -c "cd $(IOS_DIR) && xcodebuild test -scheme VoiceCodeMac -destination 'platform=macOS' $(MAC_XCODE_ARGS) -only-testing:VoiceCodeMacUITests/SettingsDialogUITests/testSettingsDialogLayout"

# Run the macOS app
run-mac: generate-project
	$(WRAP) bash -c "cd $(IOS_DIR) && xcodebuild build -scheme VoiceCodeMac -destination 'platform=macOS' -derivedDataPath build $(MAC_SIGN_ARGS)"
	@open $(MAC_APP)

# Run the already-built macOS app without rebuilding
run-mac-only:
	@test -d $(MAC_APP) || { echo "No built app at $(MAC_APP) - run: make run-mac"; exit 1; }
	@open $(MAC_APP)

# Show how the built macOS app is signed, and whether macOS will keep its permissions
# across rebuilds. A designated requirement of `cdhash H"..."` is ad hoc: it changes with
# every build, so every build prompts again. `identifier "..." and certificate leaf = H"..."`
# (or an anchor on a named certificate) is stable: grants carry over.
mac-sign-check:
	@test -d $(MAC_APP) || { echo "No built app at $(MAC_APP) - run: make run-mac"; exit 1; }
	@echo "App: $(MAC_APP)"
	@codesign -dv $(MAC_APP) 2>&1 | grep -E '^(Identifier|Signature|Authority|TeamIdentifier)' || true
	@dr=$$(codesign -d -r- $(MAC_APP) 2>&1 | sed -n 's/^#* *designated => //p'); \
	echo "Designated requirement: $$dr"; \
	case "$$dr" in \
	  *cdhash*) echo "RESULT: ad hoc - macOS will ask for permissions again after every rebuild. Set MAC_SIGN_IDENTITY (see the comment above build-mac in the Makefile)." ;; \
	  *certificate*|*anchor*) echo "RESULT: stable identity - permission grants survive rebuilds." ;; \
	  *) echo "RESULT: could not read the designated requirement." ;; \
	esac

# Clean macOS build artifacts
clean-mac:
	cd $(IOS_DIR) && xcodebuild clean -scheme VoiceCodeMac

# List available schemes
list-schemes: generate-project
	@cd $(IOS_DIR) && xcodebuild -list

# macOS release targets (sign, notarize, package for distribution)

# Complete release workflow: build → notarize → package
release-mac: generate-project
	./scripts/publish-mac.sh release

# Build and sign with Developer ID (no notarization)
release-mac-build: generate-project
	./scripts/publish-mac.sh build

# Notarize existing build
release-mac-notarize:
	./scripts/publish-mac.sh notarize

# Create distribution zip from notarized app
release-mac-package:
	./scripts/publish-mac.sh package

# ==============================================================================
# React Native Frontend
# ==============================================================================

FRONTEND_DIR := frontend

# Install frontend npm dependencies
rn-deps:
	cd $(FRONTEND_DIR) && npm install

# Start shadow-cljs watch (dev build)
rn-watch: rn-deps
	cd $(FRONTEND_DIR) && npx shadow-cljs watch app

# Compile and run ClojureScript tests
rn-test: rn-deps
	$(WRAP) bash -c "cd $(FRONTEND_DIR) && npx shadow-cljs compile test && node out/test.js"

# Run ClojureScript tests in watch mode
rn-test-watch: rn-deps
	cd $(FRONTEND_DIR) && npx shadow-cljs watch test

# Build production ClojureScript bundle
rn-release: rn-deps
	$(WRAP) bash -c "cd $(FRONTEND_DIR) && npx shadow-cljs release app"

# Connect CLJS REPL to running app
rn-repl: rn-deps
	cd $(FRONTEND_DIR) && npx shadow-cljs cljs-repl app

# Remove frontend build artifacts
rn-clean:
	rm -rf $(FRONTEND_DIR)/app $(FRONTEND_DIR)/out $(FRONTEND_DIR)/.shadow-cljs

# Recipe markdown generation
# Regenerates all recipe markdown files from the canonical definitions in recipes.clj
# Run this before committing any changes to recipes.clj to keep docs in sync
recipe-sync:
	@echo "Regenerating recipe markdown from recipes.clj..."
	@cd $(BACKEND_DIR) && clojure -M:main -m voice-code.cli sync ../recipes
	@echo "✅ Recipe markdown files synced"
