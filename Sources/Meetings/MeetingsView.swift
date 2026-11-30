import AVFoundation
import AppKit
import EventKit
import SwiftUI

/// Settings → Meetings. Three full-width screens instead of cramped columns:
/// the home list (search, people, meetings by day), one meeting, and the
/// meeting settings.
struct MeetingsView: View {
    enum Route: Equatable {
        case home
        case meeting(UUID)
        case settings
    }

    @ObservedObject private var store = MeetingStore.shared
    @ObservedObject private var recorder = MeetingRecorder.shared
    @State private var route: Route = .home

    var body: some View {
        Group {
            switch route {
            case .home:
                MeetingsHomeView(route: $route)
            case .meeting(let id):
                if let live = recorder.current, live.id == id {
                    MeetingDetailView(meeting: live, isLive: true, route: $route)
                } else if let meeting = store.meetings.first(where: { $0.id == id }) {
                    MeetingDetailView(meeting: meeting, isLive: false, route: $route)
                } else {
                    MeetingsHomeView(route: $route)
                }
            case .settings:
                MeetingSettingsView(route: $route)
            }
        }
        .animation(.smooth(duration: 0.2), value: route)
        .onAppear(perform: openRequestedMeeting)
        .onReceive(NotificationCenter.default.publisher(for: .showMeetings)) { _ in openRequestedMeeting() }
    }

    private func openRequestedMeeting() {
        guard let raw = UserDefaults.standard.string(forKey: MeetingsNavigator.selectedMeetingKey),
              let id = UUID(uuidString: raw) else { return }
        UserDefaults.standard.removeObject(forKey: MeetingsNavigator.selectedMeetingKey)
        route = .meeting(id)
    }
}

private let cardShape = RoundedRectangle(cornerRadius: 20, style: .continuous)

// MARK: - Home

private struct MeetingsHomeView: View {
    @Binding var route: MeetingsView.Route
    @ObservedObject private var store = MeetingStore.shared
    @ObservedObject private var recorder = MeetingRecorder.shared
    @State private var query = ""
    @State private var person: String?

    private var results: [MeetingRecord] {
        var meetings = store.search(query)
        if let person { meetings = meetings.filter { $0.attendees.contains(person) } }
        return meetings.filter { $0.id != recorder.current?.id }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                searchField
                if !store.people.isEmpty { peopleRow }
                if let live = recorder.current {
                    MeetingCard(meeting: live, isLive: true, query: "") { route = .meeting(live.id) }
                }
                if !recorder.isEnabled, store.meetings.isEmpty {
                    MeetingsOffState()
                } else if store.meetings.isEmpty, recorder.current == nil {
                    MeetingsEmptyState()
                } else if results.isEmpty, recorder.current == nil || !query.isEmpty {
                    Text("Nothing matches \u{201C}\(query.isEmpty ? (person ?? "") : query)\u{201D}.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 40)
                } else {
                    ForEach(groupedByDay, id: \.day) { group in
                        VStack(alignment: .leading, spacing: 10) {
                            Text(group.day)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.secondary)
                            ForEach(group.meetings) { meeting in
                                MeetingCard(meeting: meeting, isLive: false, query: query) { route = .meeting(meeting.id) }
                            }
                        }
                    }
                }
            }
            .padding(24)
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Meetings")
                    .font(.largeTitle.weight(.bold))
                HStack(spacing: 6) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 7, height: 7)
                    Text(statusText)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            Toggle("Meeting notes", isOn: Binding(get: { recorder.isEnabled }, set: { recorder.isEnabled = $0 }))
                .toggleStyle(.switch)
                .labelsHidden()
                .help(recorder.isEnabled ? "Turn meeting notes off" : "Turn meeting notes on")
            if recorder.isEnabled, recorder.phase == .idle {
                Button {
                    recorder.start(app: nil, automatic: false)
                } label: {
                    Label("New Meeting", systemImage: "plus")
                }
                .buttonStyle(.glass)
                .controlSize(.large)
            }
            Button {
                route = .settings
            } label: {
                Image(systemName: "gearshape")
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .controlSize(.large)
            .help("Meeting settings")
        }
    }

    private var statusColor: Color {
        guard recorder.isEnabled else { return .secondary }
        switch recorder.phase {
        case .recording: return .red
        case .finishing: return .yellow
        case .idle: return recorder.startMode == .off ? .secondary : .green
        }
    }

    private var statusText: String {
        guard recorder.isEnabled else { return "Meeting notes are off" }
        switch recorder.phase {
        case .recording: return "Taking notes now"
        case .finishing: return "Writing notes…"
        case .idle:
            switch recorder.startMode {
            case .automatic: return "Listening for calls — notes start on their own"
            case .ask: return "Listening for calls — you'll be asked first"
            case .off: return "Call detection is off"
            }
        }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Search titles, people, notes, and transcripts", text: $query)
                .textFieldStyle(.plain)
            if !query.isEmpty {
                Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
            }
        }
        .font(.body)
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .glassEffect(.regular, in: Capsule())
    }

    private var peopleRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(store.people.prefix(12), id: \.self) { name in
                    Button {
                        person = person == name ? nil : name
                    } label: {
                        HStack(spacing: 6) {
                            InitialsBadge(name: name, size: 20)
                            Text(name).lineLimit(1)
                        }
                        .padding(.leading, 4)
                        .padding(.trailing, 10)
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(.plain)
                    .glassEffect(person == name ? .regular.tint(.primary.opacity(0.18)) : .regular, in: Capsule())
                }
            }
            .padding(.vertical, 2)
        }
    }

    private var groupedByDay: [(day: String, meetings: [MeetingRecord])] {
        let calendar = Calendar.current
        var groups: [(day: String, meetings: [MeetingRecord])] = []
        for meeting in results {
            let day: String
            if calendar.isDateInToday(meeting.startedAt) {
                day = "Today"
            } else if calendar.isDateInYesterday(meeting.startedAt) {
                day = "Yesterday"
            } else {
                day = meeting.startedAt.formatted(.dateTime.weekday(.wide).month(.abbreviated).day())
            }
            if groups.last?.day == day {
                groups[groups.count - 1].meetings.append(meeting)
            } else {
                groups.append((day, [meeting]))
            }
        }
        return groups
    }
}

private struct MeetingsOffState: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Meeting notes are off")
                .font(.title3.weight(.semibold))
            Text("Megaphone won't watch for calls, show the notepad, or record anything. Turn the switch above back on whenever you want notes again.")
                .foregroundStyle(.secondary)
        }
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: cardShape)
    }
}

private struct MeetingsEmptyState: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Megaphone takes notes in your meetings on its own")
                .font(.title3.weight(.semibold))
            step("phone.connection", "Join a call", "Zoom, Google Meet, Teams, FaceTime, Webex, Slack, or Discord. Megaphone notices within seconds — no bot joins the call.")
            step("square.and.pencil", "Jot down what matters", "A small notepad floats over your call. Type a few words or nothing at all.")
            step("sparkles", "Get finished notes", "When the call ends, your notes are written on your Mac — summary, decisions, action items, and the full transcript, filed by date.")
            Text("Audio is never saved and nothing leaves your Mac.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: cardShape)
    }

    private func step(_ icon: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: icon)
                .font(.title3)
                .frame(width: 36, height: 36)
                .background(Circle().fill(.primary.opacity(0.08)))
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                Text(detail).foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Card

private struct MeetingCard: View {
    let meeting: MeetingRecord
    let isLive: Bool
    let query: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Text(meeting.title)
                        .font(.headline)
                        .lineLimit(1)
                    Spacer()
                    status
                }
                Text(meta)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let snippet {
                    Text(snippet)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if !meeting.attendees.isEmpty || actionCount > 0 {
                    HStack(spacing: 8) {
                        HStack(spacing: -6) {
                            ForEach(meeting.attendees.prefix(5), id: \.self) { InitialsBadge(name: $0, size: 22) }
                        }
                        if meeting.attendees.count > 5 {
                            Text("+\(meeting.attendees.count - 5)").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if actionCount > 0 {
                            Label("\(actionCount) action item\(actionCount == 1 ? "" : "s")", systemImage: "checklist")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(cardShape)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: cardShape)
    }

    @ViewBuilder
    private var status: some View {
        if isLive {
            Label("Live", systemImage: "record.circle")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.red)
        } else if meeting.status == .processing {
            ProgressView().controlSize(.mini)
        }
    }

    private var meta: String {
        var parts = [meeting.startedAt.formatted(date: .omitted, time: .shortened)]
        if !isLive { parts.append("\(max(1, Int((meeting.duration / 60).rounded()))) min") }
        if let app = meeting.sourceApp { parts.append(app) }
        return parts.joined(separator: " · ")
    }

    private var actionCount: Int {
        meeting.notes?.actionItems.count ?? meeting.rollingState.actionItems.count
    }

    /// With a search, where it matched; otherwise the summary.
    private var snippet: String? {
        let terms = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        if let term = terms.first {
            let sources = [meeting.userNotes, meeting.notes?.summary ?? ""]
                + (meeting.notes?.sections.flatMap(\.bullets) ?? [])
                + meeting.segments.map(\.text)
            if let hit = sources.first(where: { $0.lowercased().contains(term) }) {
                return "\u{2026}" + Self.excerpt(hit, around: term) + "\u{2026}"
            }
        }
        if let summary = meeting.notes?.summary, !summary.isEmpty { return summary }
        if let topic = meeting.rollingState.topics.first { return ([topic.title] + topic.points.prefix(2)).joined(separator: " · ") }
        return nil
    }

    private static func excerpt(_ text: String, around term: String) -> String {
        guard let range = text.lowercased().range(of: term) else { return String(text.prefix(120)) }
        let offset = text.distance(from: text.startIndex, to: range.lowerBound)
        let start = text.index(text.startIndex, offsetBy: max(0, offset - 50))
        let end = text.index(start, offsetBy: min(140, text.distance(from: start, to: text.endIndex)))
        return String(text[start..<end]).trimmingCharacters(in: .whitespaces)
    }
}

private struct InitialsBadge: View {
    let name: String
    let size: CGFloat

    var body: some View {
        Text(initials)
            .font(.system(size: size * 0.42, weight: .semibold))
            .frame(width: size, height: size)
            .background(Circle().fill(.primary.opacity(0.14)))
            .overlay(Circle().stroke(.background, lineWidth: 1.5))
            .help(name)
    }

    private var initials: String {
        let parts = name.split(whereSeparator: { $0 == " " || $0 == "." || $0 == "@" }).prefix(2)
        return parts.compactMap(\.first).map { String($0).uppercased() }.joined()
    }
}

// MARK: - Detail

private struct MeetingDetailView: View {
    enum Tab: String, CaseIterable {
        case notes = "Notes"
        case transcript = "Transcript"
        case mine = "My Notes"
    }

    let meeting: MeetingRecord
    let isLive: Bool
    @Binding var route: MeetingsView.Route
    @ObservedObject private var recorder = MeetingRecorder.shared
    @ObservedObject private var store = MeetingStore.shared
    @State private var tab: Tab = .notes
    @State private var title = ""
    @State private var confirmingDelete = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                topBar
                titleBlock
                Picker("", selection: $tab) {
                    ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 360)

                Group {
                    switch tab {
                    case .notes: notesBody
                    case .transcript: transcriptBody
                    case .mine: myNotesBody
                    }
                }
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
                .glassEffect(.regular, in: cardShape)

                if !related.isEmpty { relatedSection }
            }
            .padding(24)
        }
        .onAppear { title = meeting.title }
        .onChange(of: meeting.title) { _, newValue in title = newValue }
        .confirmationDialog("Delete \u{201C}\(meeting.title)\u{201D}?", isPresented: $confirmingDelete) {
            Button("Delete", role: .destructive) {
                store.delete(meeting)
                route = .home
            }
        } message: {
            Text("The notes, transcript, and Markdown file are removed.")
        }
    }

    private var topBar: some View {
        HStack(spacing: 8) {
            Button {
                route = .home
            } label: {
                Label("Meetings", systemImage: "chevron.left")
            }
            .buttonStyle(.glass)
            Spacer()
            if isLive {
                Button {
                    recorder.stop()
                } label: {
                    Label("End Meeting", systemImage: "stop.fill")
                }
                .buttonStyle(.glassProminent)
                .tint(.red)
            } else {
                Group {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(MeetingMarkdown.render(meeting), forType: .string)
                    } label: {
                        Label("Copy", systemImage: "doc.on.doc")
                    }
                    .help("Copy the notes as Markdown")
                    Button {
                        store.revealInFinder(meeting)
                    } label: {
                        Label("Show in Finder", systemImage: "folder")
                    }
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
                .buttonStyle(.glass)
            }
        }
    }

    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField("Title", text: $title)
                .textFieldStyle(.plain)
                .font(.largeTitle.weight(.bold))
                .onSubmit(commitTitle)
            Text(subtitle)
                .font(.callout)
                .foregroundStyle(.secondary)
            if !meeting.attendees.isEmpty {
                HStack(spacing: 6) {
                    ForEach(meeting.attendees.prefix(8), id: \.self) { name in
                        HStack(spacing: 5) {
                            InitialsBadge(name: name, size: 18)
                            Text(name).font(.caption)
                        }
                        .padding(.leading, 3)
                        .padding(.trailing, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(.primary.opacity(0.06)))
                    }
                }
            }
        }
    }

    private func commitTitle() {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != meeting.title else { return }
        if isLive {
            recorder.rename(to: trimmed)
        } else {
            var record = meeting
            record.title = trimmed
            record.titleSource = .user
            store.save(record)
        }
    }

    private var subtitle: String {
        var parts = [meeting.startedAt.formatted(date: .complete, time: .shortened)]
        if !isLive { parts.append("\(max(1, Int((meeting.duration / 60).rounded()))) min") }
        if let app = meeting.sourceApp { parts.append(app) }
        if meeting.template != .standard { parts.append(meeting.template.title) }
        return parts.joined(separator: " · ")
    }

    // Notes

    @ViewBuilder
    private var notesBody: some View {
        if let notes = meeting.notes {
            VStack(alignment: .leading, spacing: 20) {
                if !notes.summary.isEmpty {
                    Text(notes.summary).font(.title3)
                }
                ForEach(Array(notes.sections.enumerated()), id: \.offset) { _, section in
                    bulletSection(section.heading, section.bullets)
                }
                bulletSection("Decisions", notes.decisions)
                actionItems(notes.actionItems)
                bulletSection("Follow-ups", notes.followUps)
            }
        } else if !meeting.rollingState.isEmpty {
            VStack(alignment: .leading, spacing: 20) {
                Label(isLive ? "Live notes — updated every few minutes" : "Writing the final notes…", systemImage: "sparkles")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ForEach(Array(meeting.rollingState.topics.enumerated()), id: \.offset) { _, topic in
                    bulletSection(topic.title, topic.points)
                }
                bulletSection("Decisions", meeting.rollingState.decisions)
                actionItems(meeting.rollingState.actionItems)
                bulletSection("Open questions", meeting.rollingState.openQuestions)
            }
        } else {
            Text(emptyNotesMessage).foregroundStyle(.secondary)
        }
    }

    private var emptyNotesMessage: String {
        switch meeting.status {
        case .live: return "Notes start appearing a few minutes into the meeting."
        case .processing: return "Writing notes…"
        case .transcriptOnly: return "Apple Intelligence wasn't available, so the transcript and your own notes were saved without AI notes. Turn it on in System Settings, then choose Regenerate Notes."
        case .ready: return "Nothing was said in this meeting."
        }
    }

    private func bulletSection(_ title: String, _ bullets: [String]) -> some View {
        Group {
            if !bullets.isEmpty {
                VStack(alignment: .leading, spacing: 7) {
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

    private func actionItems(_ items: [MeetingActionItem]) -> some View {
        Group {
            if !items.isEmpty {
                VStack(alignment: .leading, spacing: 7) {
                    Text("Action items").font(.headline)
                    ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: "circle").font(.caption).foregroundStyle(.secondary)
                            Text(item.task)
                            if let owner = item.owner {
                                Text(owner)
                                    .font(.caption.weight(.medium))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill(.primary.opacity(0.08)))
                            }
                        }
                    }
                }
            }
        }
    }

    // Transcript

    @ViewBuilder
    private var transcriptBody: some View {
        let lines = MeetingTranscript.merged(MeetingTranscript.removingEchoes(meeting.segments))
        if lines.isEmpty {
            Text(isLive ? "Listening…" : "No speech was captured.").foregroundStyle(.secondary)
        } else {
            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(lines) { line in
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(MeetingTranscript.timestamp(line.start))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.tertiary)
                            .frame(width: 50, alignment: .leading)
                        Text(line.speaker.label)
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(line.speaker == .me ? .primary : .secondary)
                            .frame(width: 42, alignment: .leading)
                        Text(line.text)
                    }
                }
            }
        }
    }

    // Mine

    @ViewBuilder
    private var myNotesBody: some View {
        if isLive {
            TextEditor(text: $recorder.notepad)
                .scrollContentBackground(.hidden)
                .frame(minHeight: 200)
        } else if meeting.userNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Text("You didn't write anything during this meeting — the notes were built from the conversation.")
                .foregroundStyle(.secondary)
        } else {
            Text(meeting.userNotes)
        }
    }

    // Related

    private var related: [MeetingRecord] { Array(store.series(of: meeting).prefix(5)) }

    private var relatedSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Earlier in this series")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            ForEach(related) { meeting in
                MeetingCard(meeting: meeting, isLive: false, query: "") { route = .meeting(meeting.id) }
            }
        }
    }
}

// MARK: - Settings

private struct MeetingSettingsView: View {
    @Binding var route: MeetingsView.Route
    @ObservedObject private var recorder = MeetingRecorder.shared
    @ObservedObject private var store = MeetingStore.shared
    @State private var calendarStatus = EKEventStore.authorizationStatus(for: .event)

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    Button {
                        route = .home
                    } label: {
                        Label("Meetings", systemImage: "chevron.left")
                    }
                    .buttonStyle(.glass)
                    Spacer()
                }
                Text("Meeting Settings")
                    .font(.largeTitle.weight(.bold))

                section("Meeting notes", icon: "person.2.wave.2") {
                    Toggle("Take meeting notes", isOn: Binding(get: { recorder.isEnabled }, set: { recorder.isEnabled = $0 }))
                    Text("Turn this off to stop Megaphone from watching for calls or recording anything. Your saved meetings stay here.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Group {
                section("When a call starts", icon: "phone.connection") {
                    Picker("", selection: Binding(get: { recorder.startMode }, set: { recorder.startMode = $0 })) {
                        ForEach(MeetingRecorder.StartMode.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.radioGroup)
                    .labelsHidden()
                    Text("Notes stop on their own when the call ends. A call in a browser asks first unless your calendar has a meeting with a join link right then.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                section("Apps to watch", icon: "app.badge") {
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 8) {
                        ForEach(MeetingApp.defaultCatalog, id: \.id) { app in
                            Toggle(app.isBrowser ? "\(app.displayName) (Meet, web calls)" : app.displayName, isOn: Binding(
                                get: { !recorder.disabledAppIDs.contains(app.id) },
                                set: { on in
                                    var disabled = recorder.disabledAppIDs
                                    if on { disabled.remove(app.id) } else { disabled.insert(app.id) }
                                    recorder.disabledAppIDs = disabled
                                }
                            ))
                        }
                    }
                    .disabled(recorder.startMode == .off)
                }

                section("During the meeting", icon: "square.and.pencil") {
                    Toggle("Show the floating notepad", isOn: Binding(get: { recorder.showNotepad }, set: { recorder.showNotepad = $0 }))
                    Toggle("Show live captions in the notepad", isOn: Binding(get: { recorder.liveCaptions }, set: { recorder.liveCaptions = $0 }))
                        .disabled(!recorder.showNotepad)
                }

                section("Notes", icon: "sparkles") {
                    Picker("Template", selection: Binding(
                        get: { recorder.defaultTemplate?.rawValue ?? "auto" },
                        set: { recorder.defaultTemplate = MeetingTemplate(rawValue: $0) }
                    )) {
                        Text("Pick from the meeting title").tag("auto")
                        Divider()
                        ForEach(MeetingTemplate.allCases, id: \.self) { Text($0.title).tag($0.rawValue) }
                    }
                    .frame(maxWidth: 360)
                    Text("Titles come from your calendar when there's an event; otherwise the notes name the meeting. A title you type is never changed.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                section("Calendar", icon: "calendar") {
                    Toggle("Use calendar events for titles and attendees", isOn: Binding(get: { recorder.useCalendar }, set: { recorder.useCalendar = $0 }))
                    HStack {
                        permissionLabel(calendarStatus == .fullAccess, granted: "Calendar connected", missing: "Calendar not connected")
                        Spacer()
                        if calendarStatus == .notDetermined {
                            Button("Connect Calendar") {
                                Task {
                                    _ = await MeetingCalendar.requestAccess()
                                    calendarStatus = EKEventStore.authorizationStatus(for: .event)
                                }
                            }
                            .buttonStyle(.glass)
                        } else if calendarStatus != .fullAccess {
                            Button("Open Settings") { openPrivacy("Privacy_Calendars") }
                                .buttonStyle(.glass)
                        }
                    }
                }

                section("Storage", icon: "folder") {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Notes folder")
                            Text(store.notesFolder.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer()
                        Button("Show") { NSWorkspace.shared.open(store.notesFolder) }
                            .buttonStyle(.glass)
                        Button("Change…", action: chooseFolder)
                            .buttonStyle(.glass)
                    }
                    Text("One Markdown file per meeting, filed by year and month. Works with Obsidian, Notes, and anything that reads Markdown.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Toggle("Include the full transcript in each file", isOn: Binding(
                        get: { store.includeTranscriptInMarkdown },
                        set: { store.includeTranscriptInMarkdown = $0 }
                    ))
                    Picker("Delete meetings after", selection: Binding(get: { store.retentionDays }, set: { store.retentionDays = $0 })) {
                        Text("Never").tag(0)
                        Text("30 days").tag(30)
                        Text("90 days").tag(90)
                        Text("1 year").tag(365)
                    }
                    .frame(maxWidth: 360)
                }

                }
                .disabled(!recorder.isEnabled)
                .opacity(recorder.isEnabled ? 1 : 0.5)

                section("Permissions", icon: "lock.shield") {
                    HStack {
                        permissionLabel(AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
                                        granted: "Microphone allowed", missing: "Microphone not allowed")
                        Spacer()
                        Button("Open Settings") { openPrivacy("Privacy_Microphone") }
                            .buttonStyle(.glass)
                    }
                    HStack {
                        Label("System audio — needed to hear the other side of the call", systemImage: "speaker.wave.2")
                        Spacer()
                        Button("Open Settings") { openPrivacy("Privacy_ScreenCapture") }
                            .buttonStyle(.glass)
                    }
                    Text("macOS lists this under Screen & System Audio Recording → System Audio Recording Only. Audio is transcribed as it plays and never saved.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(24)
        }
    }

    private func section<Content: View>(_ title: String, icon: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(title, systemImage: icon)
                .font(.headline)
            content()
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: cardShape)
    }

    private func permissionLabel(_ granted: Bool, granted grantedText: String, missing: String) -> some View {
        Label(granted ? grantedText : missing, systemImage: granted ? "checkmark.circle.fill" : "exclamationmark.circle")
            .foregroundStyle(granted ? .green : .orange)
    }

    private func openPrivacy(_ anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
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
