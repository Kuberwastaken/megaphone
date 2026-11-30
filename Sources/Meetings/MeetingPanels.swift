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
            if UserDefaults.standard.object(forKey: MeetingRecorder.showNotepadKey) as? Bool ?? true {
                showNotepad()
            }
        case .idle:
            notepadPanel?.orderOut(nil)
            notepadPanel = nil
        case .finishing:
            break
        }
    }

    func showNotepad() {
        if let notepadPanel {
            notepadPanel.orderFrontRegardless()
            return
        }
        let panel = MeetingPanel(size: NSSize(width: 340, height: 420))
        panel.contentView = NSHostingView(rootView: MeetingNotepadView(onCollapse: { [weak panel] collapsed in
            guard let panel else { return }
            // Keep the top edge pinned while the panel grows or shrinks.
            var frame = panel.frame
            let height: CGFloat = collapsed ? 64 : 420
            frame.origin.y += frame.height - height
            frame.size.height = height
            panel.setFrame(frame, display: true, animate: true)
        }).environmentObject(recorder))
        position(panel, below: 8)
        panel.orderFrontRegardless()
        notepadPanel = panel
    }

    private enum Toast { case detected, finished }

    private func showToast(_ kind: Toast) {
        hideToast()
        let panel = MeetingPanel(size: NSSize(width: 340, height: 74))
        let view: AnyView
        switch kind {
        case .detected:
            view = AnyView(MeetingDetectedToast().environmentObject(recorder))
        case .finished:
            view = AnyView(MeetingFinishedToast(onOpen: { [weak self] record in
                self?.hideToast()
                MeetingsNavigator.open(record)
            }).environmentObject(recorder))
        }
        panel.contentView = NSHostingView(rootView: view)
        position(panel, below: notepadPanel == nil ? 8 : 436)
        panel.orderFrontRegardless()
        toastPanel = panel

        toastDismissal?.cancel()
        let dismissal = DispatchWorkItem { [weak self] in
            if kind == .finished { self?.recorder.dismissFinished() }
            self?.hideToast()
        }
        toastDismissal = dismissal
        DispatchQueue.main.asyncAfter(deadline: .now() + (kind == .detected ? 30 : 10), execute: dismissal)
    }

    private func hideToast() {
        toastPanel?.orderOut(nil)
        toastPanel = nil
    }

    /// Top-right of the screen with the pointer, under the menu bar.
    private func position(_ panel: NSPanel, below offset: CGFloat) {
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return }
        let size = panel.frame.size
        panel.setFrameOrigin(NSPoint(x: visible.maxX - size.width - 12, y: visible.maxY - size.height - offset))
    }
}

/// Opens the Meetings page in Settings, optionally at one meeting.
enum MeetingsNavigator {
    static let selectedMeetingKey = "meetings_selected_id"

    @MainActor
    static func open(_ record: MeetingRecord? = nil) {
        if let record {
            UserDefaults.standard.set(record.id.uuidString, forKey: selectedMeetingKey)
        }
        NotificationCenter.default.post(name: .showMeetings, object: nil)
    }
}

extension Notification.Name {
    static let showMeetings = Notification.Name("MegaphoneShowMeetings")
}

// MARK: - Notepad

private struct MeetingNotepadView: View {
    @EnvironmentObject private var recorder: MeetingRecorder
    let onCollapse: (Bool) -> Void
    @State private var collapsed = false
    @FocusState private var notesFocused: Bool

    private let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)

    var body: some View {
        VStack(spacing: 10) {
            header
            if !collapsed {
                titleField
                notesEditor
                caption
            }
        }
        .padding(14)
        .frame(width: 340, height: collapsed ? 64 : 420, alignment: .top)
        .glassEffect(.regular, in: shape)
        .animation(.smooth(duration: 0.25), value: collapsed)
        .onChange(of: collapsed) { _, isCollapsed in onCollapse(isCollapsed) }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(recorder.phase == .recording ? Color.red : Color.secondary)
                .frame(width: 9, height: 9)
                .phaseAnimator([false, true]) { dot, pulse in dot.opacity(pulse ? 0.35 : 1) }
            VStack(alignment: .leading, spacing: 1) {
                Text(recorder.phase == .finishing ? "Writing notes…" : "Taking notes")
                    .font(.callout.weight(.semibold))
                if let started = recorder.current?.startedAt {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text("\(recorder.current?.sourceApp ?? "Meeting") · \(MeetingTranscript.timestamp(context.date.timeIntervalSince(started)))")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Spacer()
            Button {
                collapsed.toggle()
            } label: {
                Image(systemName: collapsed ? "chevron.down" : "chevron.up")
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .help(collapsed ? "Show notepad" : "Collapse")

            Button {
                recorder.stop()
            } label: {
                Image(systemName: "stop.fill")
            }
            .buttonStyle(.glassProminent)
            .buttonBorderShape(.circle)
            .tint(.red)
            .disabled(recorder.phase != .recording)
            .help("End meeting and write notes")
        }
    }

    private var titleField: some View {
        TextField("Title", text: Binding(
            get: { recorder.current?.title ?? "" },
            set: { recorder.rename(to: $0) }
        ))
        .textFieldStyle(.plain)
        .font(.title3.weight(.semibold))
    }

    private var notesEditor: some View {
        ZStack(alignment: .topLeading) {
            if recorder.notepad.isEmpty {
                Text("Jot down anything that matters.\nMegaphone writes up the rest.")
                    .foregroundStyle(.tertiary)
                    .padding(.top, 1)
                    .allowsHitTesting(false)
            }
            TextEditor(text: $recorder.notepad)
                .scrollContentBackground(.hidden)
                .focused($notesFocused)
        }
        .font(.body)
        .frame(maxHeight: .infinity)
    }

    @ViewBuilder
    private var caption: some View {
        if !recorder.liveCaption.isEmpty {
            Text(recorder.liveCaption)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.primary.opacity(0.06)))
                .transition(.opacity)
        }
    }
}

// MARK: - Toasts

private struct MeetingDetectedToast: View {
    @EnvironmentObject private var recorder: MeetingRecorder

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "waveform.badge.mic")
                .font(.title2)
            VStack(alignment: .leading, spacing: 1) {
                Text("\(recorder.prompt?.displayName ?? "Call") detected")
                    .font(.callout.weight(.semibold))
                Text("Take notes for this meeting?")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Not now") { recorder.dismissPrompt() }
                .buttonStyle(.glass)
            Button("Take notes") { recorder.acceptPrompt() }
                .buttonStyle(.glassProminent)
        }
        .padding(14)
        .frame(width: 340, height: 74)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }
}

private struct MeetingFinishedToast: View {
    @EnvironmentObject private var recorder: MeetingRecorder
    let onOpen: (MeetingRecord) -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "checkmark.circle.fill")
                .font(.title2)
                .foregroundStyle(.green)
            VStack(alignment: .leading, spacing: 1) {
                Text("Notes ready")
                    .font(.callout.weight(.semibold))
                Text(recorder.justFinished?.title ?? "")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Button("Open") {
                if let record = recorder.justFinished { onOpen(record) }
                recorder.dismissFinished()
            }
            .buttonStyle(.glassProminent)
        }
        .padding(14)
        .frame(width: 340, height: 74)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }
}
