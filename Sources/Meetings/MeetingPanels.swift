import AppKit
import Combine
import SwiftUI

/// A borderless floating panel that can take keyboard focus without
/// activating Megaphone, so typing notes never pulls focus away from the
/// call app.
final class MeetingPanel: NSPanel {
    init(size: NSSize) {
        super.init(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: true
        )
        isFloatingPanel = true
        level = .floating
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovableByWindowBackground = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Shows and hides the meeting panels as the recorder changes state.
@MainActor
final class MeetingPanelController {
    static let shared = MeetingPanelController()

    private let recorder = MeetingRecorder.shared
    private var notepadPanel: MeetingPanel?
    private var toastPanel: MeetingPanel?
    private var cancellables: Set<AnyCancellable> = []
    private var toastDismissal: DispatchWorkItem?

    func activate() {
        recorder.$phase.removeDuplicates().sink { [weak self] phase in
            DispatchQueue.main.async { self?.phaseChanged(phase) }
        }.store(in: &cancellables)
        recorder.$prompt.removeDuplicates().sink { [weak self] app in
            DispatchQueue.main.async { app == nil ? self?.hideToast() : self?.showToast(.detected) }
        }.store(in: &cancellables)
        recorder.$justFinished.sink { [weak self] record in
            guard record != nil else { return }
            DispatchQueue.main.async { self?.showToast(.finished) }
        }.store(in: &cancellables)
    }

    private func phaseChanged(_ phase: MeetingRecorder.Phase) {
        switch phase {
        case .recording:
            hideToast()
            switch recorder.overlayMode {
            case .pill: showNotepad(expanded: false)
            case .notepad: showNotepad(expanded: true)
            case .off: break
            }
        case .idle:
            notepadPanel?.orderOut(nil)
            notepadPanel = nil
        case .finishing:
            break
        }
    }

    /// Shows the recording pill, or the open notepad when `expanded`.
    func showNotepad(expanded: Bool = true) {
        notepadPanel?.orderOut(nil)
        let panel = MeetingPanel(size: NSSize(width: 160, height: 44))
        panel.contentView = NSHostingView(rootView: MeetingNotepadView(startExpanded: expanded) { [weak self] size in
            self?.fit(to: size)
        }.environmentObject(recorder))
        position(panel, below: 8)
        panel.orderFrontRegardless()
        notepadPanel = panel
    }

    /// Sizes the panel to its content, keeping the top-right corner fixed so
    /// it grows down and to the left from where the user put it.
    private func fit(to size: CGSize) {
        guard let panel = notepadPanel, size.width > 0, size.height > 0 else { return }
        var frame = panel.frame
        guard abs(frame.width - size.width) > 0.5 || abs(frame.height - size.height) > 0.5 else { return }
        frame.origin.x += frame.width - size.width
        frame.origin.y += frame.height - size.height
        frame.size = size
        panel.setFrame(frame, display: true)
    }

    private enum Toast {
        case detected, finished

        /// A detected call waits longer for an answer than "notes ready".
        var lifetime: TimeInterval { self == .detected ? 30 : 12 }
    }

    private func showToast(_ kind: Toast) {
        hideToast()
        let lifetime = kind.lifetime
        let panel = MeetingPanel(size: NSSize(width: 340, height: 84))
        switch kind {
        case .detected:
            panel.contentView = NSHostingView(rootView: MeetingDetectedToast(lifetime: lifetime).environmentObject(recorder))
        case .finished:
            panel.contentView = NSHostingView(rootView: MeetingFinishedToast(lifetime: lifetime, onOpen: { [weak self] record in
                self?.hideToast()
                MeetingsNavigator.open(record)
            }).environmentObject(recorder))
        }
        position(panel, below: notepadPanel.map { $0.frame.height + 16 } ?? 8)
        panel.orderFrontRegardless()
        toastPanel = panel

        toastDismissal?.cancel()
        let dismissal = DispatchWorkItem { [weak self] in
            if kind == .finished { self?.recorder.dismissFinished() }
            self?.hideToast()
        }
        toastDismissal = dismissal
        DispatchQueue.main.asyncAfter(deadline: .now() + lifetime, execute: dismissal)
    }

    private func hideToast() {
        toastPanel?.orderOut(nil)
        toastPanel = nil
    }

    /// The top-right corner of the main display, just under the menu bar.
    private func position(_ panel: NSPanel, below offset: CGFloat) {
        guard let visible = (NSScreen.screens.first ?? NSScreen.main)?.visibleFrame else { return }
        let size = panel.frame.size
        panel.setFrameOrigin(NSPoint(x: visible.maxX - size.width - 10, y: visible.maxY - size.height - offset))
    }
}

/// Opens the Meetings page in Settings, optionally at one meeting.
@MainActor
enum MeetingsNavigator {
    /// The meeting to show when the Meetings page appears (it may not exist
    /// yet when this is set, so the page picks it up on appear).
    static var pendingMeetingID: UUID?

    static func open(_ record: MeetingRecord? = nil) {
        if let record { pendingMeetingID = record.id }
        NotificationCenter.default.post(name: .showMeetings, object: nil)
    }
}

extension Notification.Name {
    static let showMeetings = Notification.Name("MegaphoneShowMeetings")
}

// MARK: - Notepad

private let panelShape = RoundedRectangle(cornerRadius: 24, style: .continuous)

/// The live meeting overlay. It sizes itself to its content and reports that
/// size so the panel hugs it: a small pill by default, a notepad that grows
/// with what's in it when opened.
private struct MeetingNotepadView: View {
    @EnvironmentObject private var recorder: MeetingRecorder
    let onSize: (CGSize) -> Void
    @State private var expanded: Bool
    @State private var showLastTime = false

    init(startExpanded: Bool, onSize: @escaping (CGSize) -> Void) {
        self.onSize = onSize
        _expanded = State(initialValue: startExpanded)
    }

    var body: some View {
        Group {
            if recorder.phase == .finishing {
                finishing
            } else if expanded {
                notepad
            } else {
                pill
            }
        }
        .fixedSize()
        .onGeometryChange(for: CGSize.self) { $0.size } action: { onSize($0) }
    }

    // A quiet reminder that the meeting is being captured; click to open.
    private var pill: some View {
        Button {
            expanded = true
        } label: {
            HStack(spacing: 10) {
                LevelBars(signals: recorder.live)
                timer
                Image(systemName: "chevron.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            .frame(height: 40)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Capsule())
        .help("Open the meeting notepad")
    }

    private var notepad: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                LevelBars(signals: recorder.live)
                timer
                Spacer()
                Button { expanded = false } label: {
                    Image(systemName: "chevron.up").frame(width: 14, height: 14)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .help("Shrink to a pill")
            }

            if let last = recorder.lastTime { lastTimeCard(last) }

            TextField("Untitled meeting", text: Binding(
                get: { recorder.current?.title ?? "" },
                set: { recorder.rename(to: $0) }
            ))
            .textFieldStyle(.plain)
            .font(.system(size: 17, weight: .semibold))

            notesEditor

            if let error = recorder.lastError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if recorder.isCatchingUp || !recorder.catchUp.isEmpty { catchUpCard }
            if recorder.liveCaptions { LiveCaption(signals: recorder.live) }
            controls
        }
        .padding(16)
        .frame(width: 320, alignment: .leading)
        .glassEffect(.regular, in: panelShape)
    }

    /// Grows with the notes: two lines when empty, about ten before it
    /// scrolls. A hidden copy of the text sets the height; the editor is laid
    /// over it so its own (unbounded) ideal height never sizes the panel.
    private var notesEditor: some View {
        Text(recorder.notepad.isEmpty ? " \n " : recorder.notepad + " ")
            .font(.system(size: 14))
            .frame(maxWidth: .infinity, alignment: .leading)
            .hidden()
            .frame(maxHeight: 200, alignment: .top)
            .overlay(alignment: .topLeading) {
                if recorder.notepad.isEmpty {
                    Text("Jot anything. Megaphone uses your notes to write better ones.")
                        .font(.system(size: 14))
                        .foregroundStyle(.tertiary)
                        .allowsHitTesting(false)
                }
            }
            .overlay {
                TextEditor(text: $recorder.notepad)
                    .font(.system(size: 14))
                    .scrollContentBackground(.hidden)
                    .padding(.leading, -5)
            }
    }

    private var timer: some View {
        Group {
            if let started = recorder.current?.startedAt {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(MeetingTranscript.timestamp(context.date.timeIntervalSince(started)))
                        .font(.system(size: 13, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func lastTimeCard(_ last: MeetingRecord) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                showLastTime.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "clock.arrow.circlepath")
                    Text("Last time · \(last.startedAt.formatted(.relative(presentation: .named)))")
                    Spacer()
                    Image(systemName: showLastTime ? "chevron.up" : "chevron.down").font(.caption2)
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if showLastTime {
                if let summary = last.notes?.summary, !summary.isEmpty {
                    Text(summary).font(.caption).fixedSize(horizontal: false, vertical: true)
                }
                ForEach(Array(last.actionItems.prefix(4).enumerated()), id: \.offset) { _, item in
                    Text("• " + (item.owner.map { "\($0): " } ?? "") + item.task)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.primary.opacity(0.05)))
    }

    private var catchUpCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("Catching you up", systemImage: "sparkles").font(.caption.weight(.semibold))
                Spacer()
                Button { recorder.dismissCatchUp() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain)
                    .font(.caption)
            }
            .foregroundStyle(.secondary)
            if recorder.catchUp.isEmpty {
                ProgressView().controlSize(.small)
            } else {
                Text(recorder.catchUp)
                    .font(.callout)
                    .lineLimit(8)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.primary.opacity(0.05)))
    }

    private var controls: some View {
        HStack(spacing: 6) {
            Button { recorder.liveCaptions.toggle() } label: {
                Image(systemName: recorder.liveCaptions ? "captions.bubble.fill" : "captions.bubble")
                    .frame(width: 16, height: 16)
            }
            .help(recorder.liveCaptions ? "Hide live captions" : "Show live captions")
            Button { recorder.catchMeUp() } label: {
                Label("Catch me up", systemImage: "sparkles")
            }
            .disabled(recorder.isCatchingUp)
            .help("A quick summary of what's happening now")
            Spacer()
            StopButton { recorder.stop() }
        }
        .buttonStyle(.glass)
    }

    // After the call: stays pill-sized until the notes land.
    private var finishing: some View {
        Button {
            MeetingsNavigator.open(recorder.current)
        } label: {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Writing notes…").font(.callout.weight(.medium))
            }
            .padding(.horizontal, 16)
            .frame(height: 40)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Capsule())
        .help("Open the meeting")
    }
}

/// Stop: neutral until hovered, red when the pointer is on it.
private struct StopButton: View {
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Label("Stop", systemImage: "stop.fill")
        }
        .tint(hovering ? .red : nil)
        .buttonStyle(.glassProminent)
        .onHover { hovering = $0 }
        .help("End the meeting and write notes")
    }
}

/// Five bars driven by the call's loudness; flat when nobody is talking.
private struct LevelBars: View {
    @ObservedObject var signals: MeetingLiveSignals
    private let weights: [CGFloat] = [0.55, 0.85, 1.0, 0.75, 0.5]

    private var level: Float { signals.audioLevel }

    var body: some View {
        HStack(spacing: 2.5) {
            ForEach(weights.indices, id: \.self) { index in
                Capsule()
                    .fill(.primary.opacity(level > 0.05 ? 0.9 : 0.35))
                    .frame(width: 3, height: 4 + 14 * CGFloat(level) * weights[index])
            }
        }
        .frame(height: 18)
        .animation(.easeOut(duration: 0.12), value: level)
    }
}

private struct LiveCaption: View {
    @ObservedObject var signals: MeetingLiveSignals

    var body: some View {
        if !signals.caption.isEmpty {
            Text(signals.caption)
                .font(.caption)
                .foregroundStyle(.tertiary)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .transition(.opacity)
        }
    }
}

// MARK: - Toasts

/// Shrinking bar showing how long a toast stays.
private struct CountdownBar: View {
    let lifetime: TimeInterval
    @State private var progress: CGFloat = 1

    var body: some View {
        GeometryReader { proxy in
            Capsule()
                .fill(.primary.opacity(0.18))
                .frame(width: proxy.size.width * progress, height: 3)
        }
        .frame(height: 3)
        .onAppear { withAnimation(.linear(duration: lifetime)) { progress = 0 } }
    }
}

/// The shared toast layout: icon, two lines, actions, and a countdown.
private struct ToastChrome<Actions: View>: View {
    let icon: Image
    let title: String
    let subtitle: String
    let lifetime: TimeInterval
    @ViewBuilder var actions: Actions

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                icon.font(.title3)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.callout.weight(.semibold)).lineLimit(1)
                    Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                actions.buttonStyle(.glass)
            }
            CountdownBar(lifetime: lifetime)
        }
        .padding(.horizontal, 14)
        .padding(.top, 14)
        .padding(.bottom, 8)
        .frame(width: 340)
        .glassEffect(.regular, in: panelShape)
    }
}

private struct MeetingDetectedToast: View {
    @EnvironmentObject private var recorder: MeetingRecorder
    let lifetime: TimeInterval

    var body: some View {
        ToastChrome(
            icon: Image(systemName: "phone.connection"),
            title: "\(recorder.prompt?.displayName ?? "A call") is on",
            subtitle: "Take notes for this meeting?",
            lifetime: lifetime
        ) {
            Button("Not now") { recorder.dismissPrompt() }
            Button("Take notes") { recorder.acceptPrompt() }
        }
    }
}

private struct MeetingFinishedToast: View {
    @EnvironmentObject private var recorder: MeetingRecorder
    let lifetime: TimeInterval
    let onOpen: (MeetingRecord) -> Void

    var body: some View {
        ToastChrome(
            icon: Image(systemName: "checkmark.circle.fill").symbolRenderingMode(.multicolor),
            title: recorder.justFinished?.title ?? "Notes ready",
            subtitle: recorder.justFinished?.notes?.summary ?? "Notes are ready",
            lifetime: lifetime
        ) {
            Button("Open") {
                if let record = recorder.justFinished { onOpen(record) }
                recorder.dismissFinished()
            }
        }
    }
}
