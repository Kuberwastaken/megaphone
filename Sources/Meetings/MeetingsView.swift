import AppKit
import SwiftUI

/// Settings → Meetings: every meeting, searchable, newest first, with the
/// notes, transcript, and the user's own notes for each.
struct MeetingsView: View {
    @ObservedObject private var store = MeetingStore.shared
    @ObservedObject private var recorder = MeetingRecorder.shared
    @State private var query = ""
    @State private var selection: UUID?

    private var results: [MeetingRecord] { store.search(query) }

    var body: some View {
        HStack(spacing: 0) {
            list
                .frame(width: 250)
            Divider()
            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear(perform: restoreSelection)
        .onReceive(NotificationCenter.default.publisher(for: .showMeetings)) { _ in restoreSelection() }
    }

    private func restoreSelection() {
        if let raw = UserDefaults.standard.string(forKey: MeetingsNavigator.selectedMeetingKey),
           let id = UUID(uuidString: raw) {
            selection = id
            UserDefaults.standard.removeObject(forKey: MeetingsNavigator.selectedMeetingKey)
        } else if selection == nil {
            selection = recorder.current?.id ?? store.meetings.first?.id
        }
    }

    // MARK: List

    private var list: some View {
        VStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Search meetings", text: $query)
                    .textFieldStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .glassEffect(.regular, in: Capsule())
            .padding([.horizontal, .top], 12)

            MeetingsAutomationStrip()
                .padding(.horizontal, 12)

            if results.isEmpty {
                emptyList
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2, pinnedViews: []) {
                        ForEach(groupedByDay, id: \.day) { group in
                            Text(group.day)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 12)
                                .padding(.top, 10)
                            ForEach(group.meetings) { meeting in
                                MeetingRow(meeting: meeting, isLive: recorder.current?.id == meeting.id, isSelected: selection == meeting.id)
                                    .onTapGesture { selection = meeting.id }
                            }
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.bottom, 12)
                }
            }
        }
    }

    private var emptyList: some View {
        VStack(spacing: 8) {
            Spacer()
            Image(systemName: "person.2.wave.2")
                .font(.largeTitle)
                .foregroundStyle(.tertiary)
            Text(query.isEmpty ? "No meetings yet" : "No matches")
                .font(.headline)
            Text(query.isEmpty
                 ? "Join a call in Zoom, Meet, Teams, or FaceTime and Megaphone takes notes on its own."
                 : "Try a name, a topic, or something someone said.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)
            if query.isEmpty, recorder.phase == .idle {
                Button("Start a meeting now") { recorder.start(app: nil, automatic: false) }
                    .buttonStyle(.glass)
                    .padding(.top, 4)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private var groupedByDay: [(day: String, meetings: [MeetingRecord])] {
        let calendar = Calendar.current
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        var groups: [(day: String, meetings: [MeetingRecord])] = []
        for meeting in results {
            let day: String
            if calendar.isDateInToday(meeting.startedAt) {
                day = "Today"
            } else if calendar.isDateInYesterday(meeting.startedAt) {
                day = "Yesterday"
            } else {
                day = formatter.string(from: meeting.startedAt)
            }
            if groups.last?.day == day {
                groups[groups.count - 1].meetings.append(meeting)
            } else {
                groups.append((day, [meeting]))
            }
        }
        return groups
    }

    // MARK: Detail

    @ViewBuilder
    private var detail: some View {
        if let id = selection {
            if let live = recorder.current, live.id == id {
                MeetingDetailView(meeting: live, isLive: true)
            } else if let meeting = store.meetings.first(where: { $0.id == id }) {
                MeetingDetailView(meeting: meeting, isLive: false)
            } else {
                placeholder
            }
        } else {
            placeholder
        }
    }

    private var placeholder: some View {
        Text("Select a meeting")
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Automation settings

/// Compact on/off switches for set-and-forget behavior, plus the folder.
private struct MeetingsAutomationStrip: View {
    @ObservedObject private var recorder = MeetingRecorder.shared
    @ObservedObject private var store = MeetingStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("Detect calls automatically", isOn: Binding(
                get: { recorder.autoDetect },
                set: { recorder.autoDetect = $0 }
            ))
            Toggle("Record without asking", isOn: Binding(
                get: { recorder.autoStart },
                set: { recorder.autoStart = $0 }
            ))
            .disabled(!recorder.autoDetect)
            HStack(spacing: 6) {
                Button {
                    NSWorkspace.shared.open(store.notesFolder)
                } label: {
                    Label(store.notesFolder.lastPathComponent, systemImage: "folder")
                        .lineLimit(1)
                }
                .buttonStyle(.link)
                Spacer()
                Button("Change…", action: chooseFolder)
                    .buttonStyle(.link)
            }
            .font(.caption)
        }
        .toggleStyle(.switch)
        .controlSize(.mini)
        .font(.caption)
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.primary.opacity(0.05)))
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = store.notesFolder.deletingLastPathComponent()
        panel.prompt = "Use Folder"
        panel.message = "Meeting notes are saved here as Markdown, organized by year and month."
        if panel.runModal() == .OK, let url = panel.url {
            store.notesFolder = url
        }
    }
}

// MARK: - Rows

private struct MeetingRow: View {
    let meeting: MeetingRecord
    let isLive: Bool
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(meeting.title)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                HStack(spacing: 4) {
                    if isLive {
                        Circle().fill(.red).frame(width: 6, height: 6)
                        Text("Live")
                    } else {
                        Text(meeting.startedAt.formatted(date: .omitted, time: .shortened))
                        Text("·")
                        Text("\(max(1, Int((meeting.duration / 60).rounded()))) min")
                    }
                    if let app = meeting.sourceApp {
                        Text("·")
                        Text(app)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            Spacer(minLength: 0)
            if meeting.status == .processing {
                ProgressView().controlSize(.mini)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background {
            if isSelected {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(.clear)
                    .glassEffect(.regular.tint(.primary.opacity(0.10)), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        }
        .contentShape(Rectangle())
    }
}

// MARK: - Detail

private struct MeetingDetailView: View {
    enum Tab: String, CaseIterable {
        case notes = "Notes"
        case transcript = "Transcript"
        case mine = "My notes"
    }

    let meeting: MeetingRecord
    let isLive: Bool
    @State private var tab: Tab = .notes
    @State private var confirmingDelete = false
    @ObservedObject private var recorder = MeetingRecorder.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            Picker("", selection: $tab) {
                ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            ScrollView {
                Group {
                    switch tab {
                    case .notes: notesBody
                    case .transcript: transcriptBody
                    case .mine: myNotesBody
                    }
                }
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(18)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            }
        }
        .padding(20)
        .confirmationDialog("Delete \u{201C}\(meeting.title)\u{201D}?", isPresented: $confirmingDelete) {
            Button("Delete", role: .destructive) { MeetingStore.shared.delete(meeting) }
        } message: {
            Text("The notes, transcript, and Markdown file are removed.")
        }
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text(meeting.title)
                    .font(.title2.weight(.semibold))
                    .lineLimit(2)
                Text(subtitle)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            HStack(spacing: 8) {
                if isLive {
                    Button {
                        recorder.stop()
                    } label: {
                        Label("End", systemImage: "stop.fill")
                    }
                    .buttonStyle(.glassProminent)
                    .tint(.red)
                } else {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(MeetingMarkdown.render(meeting), forType: .string)
                    } label: {
                        Image(systemName: "doc.on.doc")
                    }
                    .help("Copy notes as Markdown")
                    Button {
                        MeetingStore.shared.revealInFinder(meeting)
                    } label: {
                        Image(systemName: "folder")
                    }
                    .help("Show in Finder")
                    Menu {
                        Button("Regenerate Notes") {
                            Task { await recorder.regenerateNotes(for: meeting) }
                        }
                        .disabled(meeting.segments.isEmpty)
                        Divider()
                        Button("Delete Meeting…", role: .destructive) { confirmingDelete = true }
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .menuIndicator(.hidden)
                }
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
        }
    }

    private var subtitle: String {
        var parts = [meeting.startedAt.formatted(date: .abbreviated, time: .shortened)]
        if !isLive { parts.append("\(max(1, Int((meeting.duration / 60).rounded()))) min") }
        if let app = meeting.sourceApp { parts.append(app) }
        if !meeting.attendees.isEmpty { parts.append(meeting.attendees.prefix(4).joined(separator: ", ")) }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private var notesBody: some View {
        if let notes = meeting.notes {
            VStack(alignment: .leading, spacing: 16) {
                if !notes.summary.isEmpty {
                    Text(notes.summary).font(.body)
                }
                ForEach(Array(notes.sections.enumerated()), id: \.offset) { _, section in
                    bulletSection(section.heading, section.bullets)
                }
                bulletSection("Decisions", notes.decisions)
                if !notes.actionItems.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Action items").font(.headline)
                        ForEach(Array(notes.actionItems.enumerated()), id: \.offset) { _, item in
                            Label {
                                Text(item.task) + Text(item.owner.map { " — \($0)" } ?? "").foregroundColor(.secondary)
                            } icon: {
                                Image(systemName: "circle")
                            }
                        }
                    }
                }
                bulletSection("Follow-ups", notes.followUps)
            }
        } else if !meeting.rollingState.isEmpty {
            VStack(alignment: .leading, spacing: 16) {
                Label(isLive ? "Live notes — updated every few minutes" : "Notes are being written…", systemImage: "sparkles")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ForEach(Array(meeting.rollingState.topics.enumerated()), id: \.offset) { _, topic in
                    bulletSection(topic.title, topic.points)
                }
                bulletSection("Decisions", meeting.rollingState.decisions)
                bulletSection("Action items", meeting.rollingState.actionItems.map { $0.task + ($0.owner.map { " — \($0)" } ?? "") })
                bulletSection("Open questions", meeting.rollingState.openQuestions)
            }
        } else {
            Text(emptyNotesMessage)
                .foregroundStyle(.secondary)
        }
    }

    private var emptyNotesMessage: String {
        switch meeting.status {
        case .live: return "Notes appear here a few minutes into the meeting."
        case .processing: return "Writing notes…"
        case .transcriptOnly: return "Apple Intelligence wasn't available, so only the transcript and your notes were saved."
        case .ready: return "Nothing was said in this meeting."
        }
    }

    private func bulletSection(_ title: String, _ bullets: [String]) -> some View {
        Group {
            if !bullets.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(title).font(.headline)
                    ForEach(Array(bullets.enumerated()), id: \.offset) { _, bullet in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text("•").foregroundStyle(.secondary)
                            Text(bullet)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var transcriptBody: some View {
        let lines = MeetingTranscript.merged(MeetingTranscript.removingEchoes(meeting.segments))
        if lines.isEmpty {
            Text("No speech yet.").foregroundStyle(.secondary)
        } else {
            LazyVStack(alignment: .leading, spacing: 10) {
                ForEach(lines) { line in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(MeetingTranscript.timestamp(line.start))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.tertiary)
                            .frame(width: 52, alignment: .leading)
                        Text(line.speaker.label)
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(line.speaker == .me ? .primary : .secondary)
                            .frame(width: 44, alignment: .leading)
                        Text(line.text)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var myNotesBody: some View {
        let notes = isLive ? recorder.notepad : meeting.userNotes
        if notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Text("You didn't write anything during this meeting. That's fine — the notes are built from the conversation.")
                .foregroundStyle(.secondary)
        } else {
            Text(notes)
        }
    }
}
