import SwiftUI
import FoundationModels

class AppDelegate: NSObject, NSApplicationDelegate {
    let appState = AppState()
    var setupWindow: NSWindow?
    private var settingsWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NetworkMonitor.shared.start()
        // Needs the spell checker, so it runs here rather than in the store.
        MainActor.assumeIsolated { appState.cleanUpLearnedDictionaryIfNeeded() }
        // Lowers the Accessibility timeout and warms apps as they activate,
        // so the first dictation into an app doesn't pay for it.
        WindowContextProvider.shared.start()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleShowSetup),
            name: .showSetup,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleShowSettings),
            name: .showSettings,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleShowMeetings),
            name: .showMeetings,
            object: nil
        )

        if !appState.hasCompletedSetup {
            showSetupWindow()
        } else {
            appState.startHotkeyMonitoring()
            appState.startAccessibilityPolling()
            Task { @MainActor in
                UpdateManager.shared.startPeriodicChecks()
            }

            // Launching with `-debug_open_settings_tab <tab>` opens Settings on
            // that tab so a screen can be reviewed without clicking through.
            // Read from the launch arguments only, so a saved setting of
            // that name can never change how the app starts.
            let launchArguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
            let debugTab = (launchArguments["debug_open_settings_tab"] as? String).flatMap(SettingsTab.init)
            if let debugTab {
                appState.selectedSettingsTab = debugTab
                showSettingsWindow()
            } else if !AXIsProcessTrusted() {
                appState.showAccessibilityAlert()
            }
            showAppleIntelligenceReadinessIfNeeded()
            startMeetingNotes()
        }

    }

    /// Meeting notes run in the background from launch: call detection, the
    /// floating notepad, and recovery of meetings interrupted by a quit.
    private func startMeetingNotes() {
        let appState = self.appState
        // Launch and setup completion are delivered on the main thread.
        MainActor.assumeIsolated {
            let recorder = MeetingRecorder.shared
            recorder.speechConfiguration = { [weak appState] in
                guard let appState else { return ("auto", "", "", nil) }
                return (appState.transcriptionLanguage, appState.speechRecognitionVocabulary,
                        appState.wordCorrections, appState.selectedMicrophoneID)
            }
            recorder.learnCorrection = { [weak appState] heard, correct in
                guard let appState else { return }
                // Exact correction: fixes the same mishearing everywhere.
                let known = TranscriptTidier.CorrectionMapping.parse(appState.wordCorrections)
                if !known.contains(where: { $0.spoken.caseInsensitiveCompare(heard) == .orderedSame }) {
                    let line = "\(heard) -> \(correct)"
                    let existing = appState.wordCorrections.trimmingCharacters(in: .whitespacesAndNewlines)
                    appState.wordCorrections = existing.isEmpty ? line : existing + "\n" + line
                }
                // Vocabulary term: biases recognition toward the right word,
                // which also helps with similar-sounding mishearings.
                _ = try? DictionaryStore.shared.addManual(correct)
            }
            MeetingPanelController.shared.activate()
            recorder.activate()
        }
    }

    @objc private func handleShowMeetings() {
        appState.selectedSettingsTab = .meetings
        showSettingsWindow()
    }

    private func showAppleIntelligenceReadinessIfNeeded() {
        let defaults = UserDefaults.standard
        let seenKey = "apple_intelligence_setup_seen_v1"
        guard !defaults.bool(forKey: seenKey), appState.smartCleanupMode == .smart else { return }

        let model = SystemLanguageModel(
            useCase: .general,
            guardrails: .permissiveContentTransformations
        )
        guard case .unavailable(.appleIntelligenceNotEnabled) = model.availability else { return }
        defaults.set(true, forKey: seenKey)

        let alert = NSAlert()
        alert.messageText = "Turn on Apple Intelligence for Smart Cleanup"
        alert.informativeText = "Smart Cleanup runs Apple's language model entirely on your Mac. You can turn it on now, or use Megaphone's instant Basic Cleanup instead."
        alert.addButton(withTitle: "Open Settings")
        alert.addButton(withTitle: "Use Basic")
        alert.addButton(withTitle: "Not Now")
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            let pane = URL(string: "x-apple.systempreferences:com.apple.Siri-Settings.extension")!
            if !NSWorkspace.shared.open(pane) {
                NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/System Settings.app"))
            }
        } else if response == .alertSecondButtonReturn {
            appState.smartCleanupMode = .basic
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard appState.hasCompletedSetup else { return true }
        if !flag {
            showSettingsWindow()
        }
        return true
    }

    @objc func handleShowSetup() {
        // Single wizard at a time — opening a second leaks the first's
        // willClose observer and breaks the bail-restore.
        if let existing = setupWindow, existing.isVisible {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let wasCompleted = appState.hasCompletedSetup
        appState.hasCompletedSetup = false
        appState.stopAccessibilityPolling()
        appState.stopHotkeyMonitoring()
        showSetupWindow()

        // Restore prior state if the user closes the wizard without completing.
        // completeSetup() flips hasCompletedSetup back to true before window.close(),
        // so the !hasCompletedSetup check below correctly skips the restore there.
        if wasCompleted, let window = setupWindow {
            NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                guard let self = self else { return }
                if !self.appState.hasCompletedSetup {
                    self.appState.hasCompletedSetup = true
                    self.appState.startHotkeyMonitoring()
                    self.appState.startAccessibilityPolling()
                    NSApp.setActivationPolicy(.accessory)
                }
                self.setupWindow = nil
            }
        }
    }

    @objc private func handleShowSettings() {
        showSettingsWindow()
    }

    private func showSettingsWindow() {
        NSApp.setActivationPolicy(.regular)

        if let settingsWindow, settingsWindow.isVisible {
            settingsWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        if settingsWindow == nil {
            presentSettingsWindow()
        } else {
            settingsWindow?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func presentSettingsWindow() {
        let settingsView = SettingsView()
            .environmentObject(appState)
        let hostingView = NSHostingView(rootView: settingsView)

        // Full-size content with a unified toolbar lets the split view's
        // floating glass sidebar run to the top of the window with the
        // traffic lights inside it, as in System Settings.
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 860, height: 600),
            styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = AppName.displayName
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.toolbar = NSToolbar(identifier: "MegaphoneSettings")
        window.toolbarStyle = .unified
        window.minSize = NSSize(width: 720, height: 480)
        window.contentView = hostingView
        window.isReleasedWhenClosed = false
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        settingsWindow = window

        NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            if self?.setupWindow == nil {
                NSApp.setActivationPolicy(.accessory)
            }
            self?.settingsWindow = nil
        }
    }


    func showSetupWindow() {
        NSApp.setActivationPolicy(.regular)

        let setupView = SetupView(onComplete: { [weak self] in
            self?.completeSetup()
        })
        .environmentObject(appState)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 680),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = AppName.displayName
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        // The content draws its own glass over the blurred desktop.
        window.isOpaque = false
        window.backgroundColor = .clear
        // Onboarding is designed as dark glass with white controls; on a
        // light desktop those controls would all but disappear.
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = NSHostingView(rootView: setupView)
        window.minSize = NSSize(width: 520, height: 680)
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.isReleasedWhenClosed = false

        self.setupWindow = window
        NSApp.activate(ignoringOtherApps: true)
    }

    func completeSetup() {
        appState.hasCompletedSetup = true
        startMeetingNotes()
        setupWindow?.close()
        setupWindow = nil
        NSApp.setActivationPolicy(.accessory)
        appState.startHotkeyMonitoring()
        appState.startAccessibilityPolling()
        Task { @MainActor in
            UpdateManager.shared.startPeriodicChecks()
        }

        if !AXIsProcessTrusted() {
            appState.showAccessibilityAlert()
        }
    }
}
