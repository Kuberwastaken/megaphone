import AppKit
import SwiftUI

/// Every dashboard tile shares this rounding, in both the hit shape and the
/// Metal glass behind it.
private let tileRadius: CGFloat = 16
private let tileShape = RoundedRectangle(cornerRadius: tileRadius, style: .continuous)

/// The menu bar dashboard, laid out like Control Center: Liquid Glass tiles
/// (see LiquidGlass.swift) over the desktop picture, each with a round icon, a
/// title, and the current value. Colour is reserved for state — the header
/// dot, and red while recording.
struct MenuBarView: View {
    @EnvironmentObject var appState: AppState
    @ObservedObject private var updateManager = UpdateManager.shared



    var body: some View {
        VStack(spacing: 8) {
            header
            permissionAlerts
            dictationTile
            if MeetingRecorder.shared.isEnabled {
                MeetingTile()
            }
            problems
            lastDictationTile
            controlTiles
            recentTile
            updateTile
            footer
        }
        .padding(10)
        .frame(width: 320)
        .liquidGlassBackdrop()
    }

    // MARK: Header

    private var status: (label: String, color: Color) {
        if appState.isRecording { return ("Recording", .red) }
        if appState.isTranscribing { return ("Transcribing", .yellow) }
        if !appState.hasAccessibility || appState.hotkeyMonitoringErrorMessage != nil {
            return ("Needs attention", .orange)
        }
        return ("Ready", .green)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text(AppName.displayName)
                .font(.headline)
            Spacer()
            Circle()
                .fill(status.color)
                .frame(width: 8, height: 8)
                .shadow(color: status.color.opacity(0.7), radius: 3)
                .phaseAnimator([false, true], trigger: appState.isRecording) { dot, pulse in
                    dot.opacity(appState.isRecording && pulse ? 0.35 : 1)
                }
                .animation(.smooth, value: status.label)
                .help(status.label)
                .accessibilityLabel(status.label)
        }
        .padding(.horizontal, 6)
        .padding(.top, 2)
    }

    // MARK: Dictation

    private var dictationTile: some View {
        Button {
            appState.toggleRecording()
        } label: {
            HStack(spacing: 12) {
                TileIcon(
                    symbol: appState.isRecording ? "stop.fill" : "mic.fill",
                    isActive: appState.isRecording,
                    activeColor: .red,
                    size: 38
                )
                VStack(alignment: .leading, spacing: 2) {
                    Text(appState.isRecording ? "Stop Dictating" : "Start Dictating")
                        .font(.body.weight(.semibold))
                    Text(appState.isTranscribing ? appState.debugStatusMessage : appState.shortcutStatusText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .contentShape(tileShape)
        }
        .buttonStyle(.plain)
        .disabled(appState.isTranscribing)
        .liquidGlass(cornerRadius: tileRadius)
        .animation(.smooth, value: appState.isRecording)
    }

    // MARK: Alerts

    @ViewBuilder
    private var permissionAlerts: some View {
        if !appState.hasAccessibility {
            alertTile("Allow Accessibility access", symbol: "exclamationmark.triangle.fill") {
                appState.showAccessibilityAlert()
            }
        }
    }

    @ViewBuilder
    private var problems: some View {
        ForEach([appState.hotkeyMonitoringErrorMessage, appState.errorMessage].compactMap { $0 }, id: \.self) { (message: String) in
            Label(message, systemImage: "xmark.octagon.fill")
                .font(.caption)
                .foregroundStyle(.red)
                .lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .liquidGlass(cornerRadius: tileRadius)
        }
    }

    private func alertTile(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                TileIcon(symbol: symbol, isActive: true, activeColor: .orange)
                Text(title)
                    .font(.callout.weight(.medium))
                Spacer(minLength: 0)
            }
            .padding(10)
            .contentShape(tileShape)
        }
        .buttonStyle(.plain)
        .liquidGlass(cornerRadius: tileRadius)
    }

    // MARK: Last dictation

    @ViewBuilder
    private var lastDictationTile: some View {
        if !appState.lastTranscript.isEmpty, !appState.isRecording, !appState.isTranscribing {
            HStack(alignment: .center, spacing: 10) {
                Text(appState.lastTranscript)
                    .font(.callout)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button {
                    appState.copyLastTranscriptToPasteboard()
                } label: {
                    TileIcon(symbol: "doc.on.clipboard", size: 28)
                }
                .help(appState.copyAgainShortcut.isDisabled
                    ? "Paste Again"
                    : "Paste Again (\(appState.copyAgainShortcut.displayName))")
                // Swap the last cleaned dictation still at the caret for the
                // literal transcript.
                Button {
                    appState.revertLastDictationToRaw()
                } label: {
                    TileIcon(symbol: "arrow.uturn.backward", size: 28)
                }
                .disabled(!appState.canRevertLastDictationToRaw)
                .help("Revert Last Cleanup")
            }
            .buttonStyle(.plain)
            .padding(10)
            .liquidGlass(cornerRadius: tileRadius)
        }
    }

    // MARK: Control tiles

    private var controlTiles: some View {
        Grid(horizontalSpacing: 8, verticalSpacing: 8) {
            GridRow {
                ControlTile(title: "Hold", value: shortcutValue(appState.holdShortcut), symbol: "hand.tap.fill") {
                    shortcutMenu(for: .hold).popUpAtMouse()
                }
                ControlTile(title: "Toggle", value: shortcutValue(appState.toggleShortcut), symbol: "switch.2") {
                    shortcutMenu(for: .toggle).popUpAtMouse()
                }
            }
            GridRow {
                ControlTile(title: "Microphone", value: microphoneName, symbol: "mic.fill") {
                    microphoneMenu().popUpAtMouse()
                }
                ControlTile(title: "Add Word", value: "From clipboard", symbol: "character.book.closed.fill") {
                    if appState.pasteWordToVocabulary() != nil {
                        VocabularyNotificationManager.shared.flashCheckmark()
                    }
                }
            }
        }
    }

    private func shortcutValue(_ binding: ShortcutBinding) -> String {
        binding.isDisabled ? "Off" : binding.displayName
    }

    private var microphoneName: String {
        appState.availableMicrophones.first { $0.uid == appState.selectedMicrophoneID }?.name ?? "System Default"
    }

    private func shortcutMenu(for role: ShortcutRole) -> NSMenu {
        let current = role == .hold ? appState.holdShortcut : appState.toggleShortcut
        let other = role == .hold ? appState.toggleShortcut : appState.holdShortcut
        let menu = NSMenu()
        let choose: (ShortcutBinding) -> Void = { [appState] binding in
            _ = appState.setShortcut(binding, for: role)
        }
        menu.addItem(ClosureMenuItem("Disabled", isOn: current.isDisabled) { choose(.disabled) })
        for preset in ShortcutPreset.allCases {
            menu.addItem(ClosureMenuItem(
                preset.title,
                isOn: current == preset.binding,
                isEnabled: preset.binding != other
            ) { choose(preset.binding) })
        }
        if let custom = appState.savedCustomShortcut(for: role) {
            menu.addItem(.separator())
            menu.addItem(ClosureMenuItem("Custom: \(custom.displayName)", isOn: current == custom) { choose(custom) })
        }
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem("Customize…") { [appState] in
            appState.selectedSettingsTab = .general
            NotificationCenter.default.post(name: .showSettings, object: nil)
        })
        return menu
    }

    private func microphoneMenu() -> NSMenu {
        let menu = NSMenu()
        let selected = appState.selectedMicrophoneID
        menu.addItem(ClosureMenuItem("System Default", isOn: selected == "default" || selected.isEmpty) { [appState] in
            appState.selectedMicrophoneID = "default"
        })
        for device in appState.availableMicrophones {
            menu.addItem(ClosureMenuItem(device.name, isOn: selected == device.uid) { [appState] in
                appState.selectedMicrophoneID = device.uid
            })
        }
        return menu
    }

    // MARK: Recent

    private var recentHistoryItems: [PipelineHistoryItem] {
        Array(appState.pipelineHistory.filter { !transcriptText(for: $0).isEmpty }.prefix(3))
    }

    private func transcriptText(for item: PipelineHistoryItem) -> String {
        // What was said, without a flag added for one prompt box.
        let cleaned = PromptOriginFlag.removingMarkers(from: item.postProcessedTranscript)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? item.rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines) : cleaned
    }

    @ViewBuilder
    private var recentTile: some View {
        if !recentHistoryItems.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Recent")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Run Log") {
                        appState.selectedSettingsTab = .runLog
                        NotificationCenter.default.post(name: .showSettings, object: nil)
                    }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                ForEach(recentHistoryItems) { item in
                    HistoryRow(text: transcriptText(for: item), date: item.timestamp)
                }
            }
            .padding(10)
            .liquidGlass(cornerRadius: tileRadius)
        }
    }

    // MARK: Updates

    /// Only shown once an update exists; checking happens in the background.
    @ViewBuilder
    private var updateTile: some View {
        if updateManager.updateAvailable {
            Button {
                updateManager.showUpdateAlert()
            } label: {
                HStack(spacing: 10) {
                    TileIcon(symbol: "arrow.down", isActive: true, activeColor: .green)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Update available")
                            .font(.callout.weight(.semibold))
                        Text(updateSubtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .padding(10)
                .contentShape(tileShape)
            }
            .buttonStyle(.plain)
            .liquidGlass(cornerRadius: tileRadius)
        }
    }

    private var updateSubtitle: String {
        switch updateManager.updateStatus {
        case .downloading:
            return "Downloading… \(Int((updateManager.downloadProgress ?? 0) * 100))%"
        case .installing, .readyToRelaunch:
            return "Installing…"
        default:
            return "Click to install"
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack {
            Button("Settings…") {
                NotificationCenter.default.post(name: .showSettings, object: nil)
            }
            Spacer()
            Button("Quit") {
                NSApplication.shared.terminate(nil)
            }
            .keyboardShortcut("q")
        }
        .buttonStyle(.plain)
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 6)
        .padding(.top, 2)
    }
}

/// Opens the notepad during a call (where it may have been closed) and the
/// Meetings page otherwise.
private struct MeetingTile: View {
    @ObservedObject private var recorder = MeetingRecorder.shared

    var body: some View {
        Button {
            if recorder.phase == .recording {
                MeetingPanelController.shared.showNotepad()
            } else {
                MeetingsNavigator.open(MeetingStore.shared.meetings.first)
            }
        } label: {
            HStack(spacing: 12) {
                TileIcon(
                    symbol: recorder.phase == .idle ? "person.2.wave.2" : "waveform",
                    isActive: recorder.phase == .recording,
                    activeColor: .red,
                    size: 38
                )
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.body.weight(.semibold))
                    subtitle
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                if recorder.phase == .idle {
                    Button("Start") { recorder.start(app: nil, automatic: false) }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                }
            }
            .padding(10)
            .contentShape(tileShape)
        }
        .buttonStyle(.plain)
        .liquidGlass(cornerRadius: tileRadius)
    }

    private var title: String {
        switch recorder.phase {
        case .idle: return "Meeting Notes (Beta)"
        case .recording: return recorder.current?.title ?? "Taking notes"
        case .finishing: return "Writing notes…"
        }
    }

    @ViewBuilder
    private var subtitle: some View {
        switch recorder.phase {
        case .idle:
            Text(recorder.autoDetect ? "Listening for calls" : "Call detection is off")
        case .recording:
            if let started = recorder.current?.startedAt {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text("Recording · \(recorder.current?.sourceApp ?? "Meeting") · \(MeetingTranscript.timestamp(context.date.timeIntervalSince(started)))")
                        .monospacedDigit()
                }
            }
        case .finishing:
            Text("Almost done")
        }
    }
}

/// Control Center's round icon: neutral glass, filled with the state colour
/// when active.
private struct TileIcon: View {
    let symbol: String
    var isActive = false
    var activeColor: Color = .accentColor
    var size: CGFloat = 30

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.42, weight: .semibold))
            .foregroundStyle(isActive ? .white : .primary)
            .frame(width: size, height: size)
            .background(
                Circle().fill(isActive ? AnyShapeStyle(activeColor) : AnyShapeStyle(.quaternary))
            )
            .contentTransition(.symbolEffect(.replace))
    }
}

/// A Control Center–style tile: round icon, title, current value.
private struct ControlTile: View {
    let title: String
    let value: String
    let symbol: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                TileIcon(symbol: symbol)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.callout.weight(.semibold))
                    Text(value)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(8)
            .frame(maxWidth: .infinity)
            .contentShape(tileShape)
        }
        .buttonStyle(.plain)
        .liquidGlass(cornerRadius: tileRadius)
    }
}

/// One recent dictation: click to copy it again.
private struct HistoryRow: View {
    let text: String
    let date: Date
    @State private var copied = false

    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            withAnimation(.smooth) { copied = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                withAnimation(.smooth) { copied = false }
            }
        } label: {
            HStack(spacing: 8) {
                Text(text.replacingOccurrences(of: "\n", with: " "))
                    .font(.callout)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(copied ? "Copied" : date.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated)))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .contentTransition(.opacity)
            }
            .contentShape(Rectangle())
            .padding(.vertical, 2)
        }
        .buttonStyle(.plain)
        .help("Copy this dictation")
    }
}

/// An NSMenuItem that runs a closure, for the native pop-up menus behind the
/// control tiles (SwiftUI's Menu flattens custom labels on macOS).
private final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(_ title: String, isOn: Bool = false, isEnabled: Bool = true, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
        state = isOn ? .on : .off
        self.isEnabled = isEnabled
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    @objc private func run() {
        handler()
    }
}

private extension NSMenu {
    func popUpAtMouse() {
        autoenablesItems = false
        popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }
}
