import AVFoundation
import AppKit
import EventKit
import SwiftUI

// Settings → Meetings. One column and one job per screen — the library, a
// meeting, settings — because the content area is narrow and mixing lists,
// detail, and settings in columns made each of them cramped.
// Neutral glass, color only for state (red = recording), secondary actions
// behind one menu, and the user's own words always in full strength.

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
        .onAppear(perform: openRequestedMeeting)
        .onReceive(NotificationCenter.default.publisher(for: .showMeetings)) { _ in openRequestedMeeting() }
    }

    private func openRequestedMeeting() {
        guard let id = MeetingsNavigator.pendingMeetingID else { return }
        MeetingsNavigator.pendingMeetingID = nil
        route = .meeting(id)
    }
}

private let contentWidth: CGFloat = 600
private let groupShape = RoundedRectangle(cornerRadius: 20, style: .continuous)

/// A centered, width-limited column.
private struct Column<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 20) { content }
            .frame(maxWidth: contentWidth, alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 28)
            .padding(.vertical, 24)
    }
}

private extension View {
    /// The round glass chrome used for every icon button in these screens.
    func circleGlassChrome() -> some View {
        buttonStyle(.glass).buttonBorderShape(.circle).controlSize(.large)
    }
}

/// A titled group of rows on one glass surface.
private struct GlassGroup<Content: View>: View {
    let title: String
    var alignment: HorizontalAlignment = .center
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.leading, 4)
            VStack(alignment: alignment, spacing: 0) { content }
                // Rows draw square hover highlights; keep them inside the
                // card's rounded corners.
                .clipShape(groupShape)
                .glassEffect(.regular, in: groupShape)
        }
    }
}

/// Marks meeting notes as a beta feature wherever it's introduced.
struct BetaBadge: View {
    var body: some View {
        Text("BETA")
            .font(.system(size: 9, weight: .bold))
            .tracking(0.6)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().strokeBorder(.secondary.opacity(0.5), lineWidth: 1))
            .accessibilityLabel("Beta")
    }
}

private struct CircleGlassButton: View {
    let symbol: String
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).frame(width: 18, height: 18)
        }
        .circleGlassChrome()
        .help(help)
    }
}

// MARK: - Home

private struct MeetingsHomeView: View {
    @Binding var route: MeetingsView.Route
    @ObservedObject private var store = MeetingStore.shared
    @ObservedObject private var recorder = MeetingRecorder.shared
    @ObservedObject private var diarizer = MeetingDiarizerModel.shared
    @AppStorage("meetings_diarizer_promo_hidden") private var diarizerPromoHidden = false
    @StateObject private var assistant = MeetingAssistant()
    @State private var query = ""
    @State private var person: String?
    @State private var upcoming: [UpcomingMeeting] = []

    private var results: [MeetingRecord] {
        var meetings = store.search(query)
        if let person { meetings = meetings.filter { $0.attendees.contains(person) } }
        return meetings.filter { $0.id != recorder.current?.id }
    }

    /// Questions get an "Ask" row on top of the filtered list.
    private var looksLikeQuestion: Bool {
        let lower = query.lowercased().trimmingCharacters(in: .whitespaces)
        let starters = ["what", "who", "when", "why", "how", "did", "do ", "does", "was", "were", "is ", "are ", "summarize", "list", "remind"]
        return lower.hasSuffix("?") || starters.contains { lower.hasPrefix($0) } || lower.split(separator: " ").count >= 5
    }

    var body: some View {
        let results = self.results
        ScrollView {
            Column {
                header
                searchField

                if !assistant.answer.isEmpty || assistant.isAnswering {
                    AnswerCard(assistant: assistant, scopeDescription: scopeDescription) { route = .meeting($0.id) }
                } else if !query.isEmpty, looksLikeQuestion {
                    askRow
                }

                if !recorder.isEnabled, store.meetings.isEmpty {
                    OffStateCard()
                } else {
                    if recorder.isEnabled {
                        ScreenContextNotice()
                    }
                    if query.isEmpty, person == nil {
                        MissingNotesNotice(count: store.meetings.filter(\.needsNotes).count)
                    }
                    if recorder.isEnabled, diarizer.status != .installed, !diarizerPromoHidden {
                        DiarizerPromoCard(hidden: $diarizerPromoHidden)
                    }
                    if let live = recorder.current {
                        group("Now") {
                            MeetingRow(meeting: live, isLive: true) { route = .meeting(live.id) }
                        }
                    }
                    if query.isEmpty, person == nil, !upcoming.isEmpty {
                        group("Coming up") {
                            ForEach(Array(upcoming.prefix(2).enumerated()), id: \.element.id) { index, event in
                                if index > 0 { RowDivider() }
                                UpcomingRow(event: event)
                            }
                        }
                    }
                    if store.meetings.isEmpty, recorder.current == nil {
                        GettingStartedCard()
                    } else if results.isEmpty, !(query.isEmpty && person == nil) {
                        Text("No meetings match.")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 24)
                    } else {
                        ForEach(groupedByDay(results), id: \.day) { day in
                            group(day.day) {
                                ForEach(Array(day.meetings.enumerated()), id: \.element.id) { index, meeting in
                                    if index > 0 { RowDivider() }
                                    MeetingRow(meeting: meeting, isLive: false) { route = .meeting(meeting.id) }
                                }
                            }
                        }
                    }
                }
            }
        }
        .onAppear { upcoming = MeetingCalendar.upcoming() }
        .onChange(of: query) { _, newValue in
            if newValue.isEmpty { assistant.clear() }
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("Meetings")
                        .font(.system(size: 28, weight: .bold))
                    BetaBadge()
                }
                HStack(spacing: 6) {
                    Circle().fill(statusColor).frame(width: 7, height: 7)
                    Text(statusText).font(.callout).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Toggle("Meeting notes", isOn: $recorder.isEnabled)
                .toggleStyle(.switch)
                .labelsHidden()
                .help(recorder.isEnabled ? "Turn meeting notes off" : "Turn meeting notes on")
            if recorder.isEnabled, recorder.phase == .idle {
                CircleGlassButton(symbol: "plus", help: "Start taking notes now") {
                    recorder.start(app: nil, automatic: false)
                }
            }
            CircleGlassButton(symbol: "gearshape", help: "Meeting settings") { route = .settings }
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
            case .automatic: return "Listening for calls"
            case .ask: return "Listening for calls · asks before recording"
            case .off: return "Not watching for calls"
            }
        }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            if let person {
                HStack(spacing: 4) {
                    Text(person).lineLimit(1)
                    Button { self.person = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain)
                        .font(.caption2.weight(.bold))
                }
                .font(.callout)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(.primary.opacity(0.10)))
            }
            TextField("Search or ask about your meetings", text: $query)
                .textFieldStyle(.plain)
                .onSubmit {
                    if looksLikeQuestion { runAsk() }
                }
            if !query.isEmpty {
                Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain)
                    .foregroundStyle(.tertiary)
            }
            if !store.people.isEmpty {
                Menu {
                    ForEach(store.people.prefix(20), id: \.self) { name in
                        Button(name) { person = name }
                    }
                } label: {
                    Image(systemName: "person.2")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Filter by person")
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 38)
        .glassEffect(.regular, in: Capsule())
    }

    private var askRow: some View {
        Button(action: runAsk) {
            HStack(spacing: 10) {
                Image(systemName: "sparkles")
                Text("Ask: \u{201C}\(query)\u{201D}").lineLimit(1)
                Spacer()
                Text("Return").font(.caption).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 16)
            .frame(height: 44)
            .contentShape(groupShape)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: groupShape)
    }

    private func runAsk() {
        assistant.question = query
        assistant.ask()
    }

    private var scopeDescription: String {
        let count = assistant.sources.count
        return count == 0 ? "No meetings matched" : "Searched \(count) meeting\(count == 1 ? "" : "s")"
    }

    private func group<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        GlassGroup(title: title, content: content)
    }

    private func groupedByDay(_ results: [MeetingRecord]) -> [(day: String, meetings: [MeetingRecord])] {
        var groups: [(day: String, meetings: [MeetingRecord])] = []
        for meeting in results {
            let day = relativeDay(meeting.startedAt)
            if groups.last?.day == day {
                groups[groups.count - 1].meetings.append(meeting)
            } else {
                groups.append((day, [meeting]))
            }
        }
        return groups
    }
}

/// "Today", "Yesterday", "3 days ago", then the date.
private func relativeDay(_ date: Date) -> String {
    let calendar = Calendar.current
    if calendar.isDateInToday(date) { return "Today" }
    if calendar.isDateInYesterday(date) { return "Yesterday" }
    let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: Date())).day ?? 0
    if days < 7 { return "\(days) days ago" }
    return date.formatted(.dateTime.weekday(.wide).month(.abbreviated).day())
}

private struct RowDivider: View {
    var body: some View {
        Divider().padding(.leading, 16)
    }
}

private struct MeetingRow: View {
    let meeting: MeetingRecord
    let isLive: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(meeting.title)
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                    Text(detail)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                status
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 58)
            .background(hovering ? Color.primary.opacity(0.05) : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }

    private var detail: String {
        var parts = [meeting.startedAt.formatted(date: .omitted, time: .shortened)]
        if !isLive { parts.append("\(max(1, Int((meeting.duration / 60).rounded()))) min") }
        if !meeting.attendees.isEmpty {
            let names = meeting.attendees.prefix(2).map { $0.split(separator: " ").first.map(String.init) ?? $0 }
            let extra = meeting.attendees.count > 2 ? " +\(meeting.attendees.count - 2)" : ""
            parts.append(names.joined(separator: ", ") + extra)
        } else if let app = meeting.sourceApp {
            parts.append(app)
        }
        return parts.joined(separator: " · ")
    }

    /// Only unusual states get a badge.
    @ViewBuilder
    private var status: some View {
        if isLive {
            HStack(spacing: 5) {
                Circle().fill(.red).frame(width: 7, height: 7)
                Text("Recording").font(.caption.weight(.medium))
            }
            .foregroundStyle(.red)
        } else if meeting.status == .processing {
            Text("Writing notes…").font(.caption).foregroundStyle(.secondary)
        } else if meeting.status == .transcriptOnly {
            Text("Transcript only").font(.caption).foregroundStyle(.secondary)
        } else if meeting.notesIssue != nil, meeting.notes != nil {
            Text("Notes incomplete").font(.caption).foregroundStyle(.secondary)
        } else if hovering {
            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
        }
    }
}

private struct UpcomingRow: View {
    let event: UpcomingMeeting

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(event.title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                Text("\(event.start.formatted(date: .omitted, time: .shortened)) – \(event.end.formatted(date: .omitted, time: .shortened)) · notes start when you join")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            if let url = event.joinURL {
                Button("Join") { NSWorkspace.shared.open(url) }
                    .buttonStyle(.glass)
            }
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 58)
    }
}

private struct AnswerCard: View {
    @ObservedObject var assistant: MeetingAssistant
    let scopeDescription: String
    let open: (MeetingRecord) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: "sparkles")
                Text(assistant.question).fontWeight(.semibold).lineLimit(2)
            }
            if assistant.answer.isEmpty {
                SkeletonLines(count: 3)
            } else {
                Text(assistant.answer)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !assistant.sources.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(scopeDescription).font(.caption).foregroundStyle(.secondary)
                    ForEach(assistant.sources) { source in
                        Button {
                            open(source)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "doc.text").foregroundStyle(.secondary)
                                Text(source.title).lineLimit(1)
                                Text(relativeDay(source.startedAt)).foregroundStyle(.tertiary)
                            }
                            .font(.callout)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: groupShape)
        .animation(.smooth(duration: 0.25), value: assistant.answer.isEmpty)
    }
}

/// Placeholder lines for text that is still being written.
private struct SkeletonLines: View {
    let count: Int
    @State private var dim = false

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            ForEach(0..<count, id: \.self) { index in
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(.primary.opacity(dim ? 0.06 : 0.12))
                    .frame(width: index == count - 1 ? 180 : nil, height: 11)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .onAppear {
            withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { dim = true }
        }
    }
}

// MARK: - Getting started and off state

private struct GettingStartedCard: View {
    @State private var calendar = EKEventStore.authorizationStatus(for: .event)
    @State private var microphone = AVCaptureDevice.authorizationStatus(for: .audio)
    @State private var intelligence = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Your meetings show up here")
                    .font(.title3.weight(.semibold))
                Text("Megaphone notices when a call starts and takes notes on its own — no bot joins the call, and nothing leaves your Mac.")
                    .foregroundStyle(.secondary)
            }
            VStack(spacing: 0) {
                permissionRow("mic", "Hear you", done: microphone == .authorized, action: "Allow") {
                    Task {
                        _ = await AVCaptureDevice.requestAccess(for: .audio)
                        microphone = AVCaptureDevice.authorizationStatus(for: .audio)
                    }
                }
                RowDivider()
                permissionRow("speaker.wave.2", "Hear the other side", done: nil, action: "Check") {
                    openPrivacy("Privacy_ScreenCapture")
                }
                RowDivider()
                permissionRow("calendar", "Know the meeting and who's there", done: calendar == .fullAccess, action: "Connect", optional: true) {
                    Task {
                        _ = await MeetingCalendar.requestAccess()
                        calendar = EKEventStore.authorizationStatus(for: .event)
                    }
                }
                RowDivider()
                permissionRow("sparkles", "Write notes on this Mac", done: intelligence, action: "Set Up") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.Siri-Settings.extension") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.primary.opacity(0.04)))
            Button {
                MeetingRecorder.shared.start(app: nil, automatic: false)
            } label: {
                Label("Start a meeting now", systemImage: "plus")
            }
            .buttonStyle(.glass)
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: groupShape)
        .task { intelligence = await MeetingSummarizer.shared.isAvailable }
    }

    /// `done == nil` means macOS gives no way to check (system audio).
    private func permissionRow(_ icon: String, _ title: String, done: Bool?, action: String, optional: Bool = false, perform: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).frame(width: 22).foregroundStyle(.secondary)
            Text(title)
            if optional {
                Text("Optional").font(.caption).foregroundStyle(.tertiary)
            }
            Spacer()
            if done == true {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            } else {
                Button(action, action: perform).buttonStyle(.glass).controlSize(.small)
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 44)
    }
}

/// Shown in the meetings feed while Megaphone cannot read the call window,
/// which is where a call's title and the people on it come from when the
/// calendar does not have them.
private struct ScreenContextNotice: View {
    @AppStorage(OnScreenContext.storageKey) private var enabled = true
    @State private var accessibilityTrusted = AXIsProcessTrusted()

    private var status: OnScreenContext.Status {
        OnScreenContext.status(enabled: enabled, accessibilityTrusted: accessibilityTrusted)
    }

    var body: some View {
        Group {
            switch status {
            case .ready:
                EmptyView()
            case .turnedOff:
                notice(
                    title: "On-screen context is off",
                    detail: "Megaphone can’t read the call window, so meetings get their title and people only from your calendar.",
                    action: "Turn On"
                ) { enabled = true }
            case .needsAccessibility:
                notice(
                    title: "Megaphone can’t see the call window",
                    detail: "Allow Accessibility so meetings can pick up their title and the people on the call.",
                    action: "Open Settings"
                ) { openPrivacy("Privacy_Accessibility") }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            accessibilityTrusted = AXIsProcessTrusted()
        }
    }

    private func notice(title: String, detail: String, action: String, perform: @escaping () -> Void) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.orange)
                .font(.title3)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 14, weight: .semibold))
                Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button(action, action: perform).buttonStyle(.glass)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: groupShape)
    }
}

/// Offers to write notes for saved meetings that only have a transcript.
private struct MissingNotesNotice: View {
    let count: Int
    @ObservedObject private var recorder = MeetingRecorder.shared

    var body: some View {
        if count > 0 || recorder.isWritingMissingNotes {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: "sparkles").foregroundStyle(.secondary).font(.title3)
                VStack(alignment: .leading, spacing: 2) {
                    Text(count == 1 ? "1 meeting is missing its notes" : "\(count) meetings are missing their notes")
                        .font(.system(size: 14, weight: .semibold))
                    Text("Their transcripts are saved. Megaphone can write the notes now, on this Mac.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                if recorder.isWritingMissingNotes {
                    ProgressView().controlSize(.small)
                } else {
                    Button("Write Notes") { Task { await recorder.writeMissingNotes() } }.buttonStyle(.glass)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassEffect(.regular, in: groupShape)
        }
    }
}

private struct OffStateCard: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Meeting notes are off").font(.title3.weight(.semibold))
            Text("Megaphone isn't watching for calls or recording anything. Turn the switch above back on whenever you want notes again.")
                .foregroundStyle(.secondary)
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: groupShape)
    }
}

/// Prominent, dismissible offer to add the optional on-device speaker-detection
/// models. Shown in the meetings feed until installed or hidden; hiding asks
/// first and points to Settings, since it can always be added there.
private struct DiarizerPromoCard: View {
    @Binding var hidden: Bool
    @ObservedObject private var model = MeetingDiarizerModel.shared
    @State private var confirmHide = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "person.2.wave.2.fill")
                    .font(.title2)
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Tell who's speaking").font(.title3.weight(.semibold))
                    Text("Add on-device speaker detection so group calls label each person instead of just “Them.” About 14 MB, and it runs entirely on your Mac — nothing is uploaded.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Button { confirmHide = true } label: {
                    Image(systemName: "xmark").font(.callout.weight(.semibold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.tertiary)
                .help("Hide this")
            }
            switch model.status {
            case .downloading(let progress):
                ProgressView(value: progress) {
                    Text("Downloading… \(Int(progress * 100))%").font(.caption).foregroundStyle(.secondary)
                }
            case .failed(let message):
                HStack(spacing: 10) {
                    Text(message).font(.caption).foregroundStyle(.red)
                    Spacer()
                    Button("Try again") { model.download() }.buttonStyle(.glass).controlSize(.small)
                }
            default:
                Button { model.download() } label: {
                    Label("Download speaker detection", systemImage: "arrow.down.circle")
                }
                .buttonStyle(.glass)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: groupShape)
        .confirmationDialog("Hide speaker detection?", isPresented: $confirmHide, titleVisibility: .visible) {
            Button("Hide") { hidden = true }
            Button("Keep showing", role: .cancel) {}
        } message: {
            Text("You can always add it later in Meeting settings → Speaker detection.")
        }
    }
}

private func openPrivacy(_ anchor: String) {
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
        NSWorkspace.shared.open(url)
    }
}

// MARK: - Meeting page

private struct MeetingDetailView: View {
    enum Tab: String, CaseIterable {
        case notes = "Notes"
        case mine = "My notes"
        case transcript = "Transcript"
    }

    let meeting: MeetingRecord
    let isLive: Bool
    @Binding var route: MeetingsView.Route
    @ObservedObject private var recorder = MeetingRecorder.shared
    @ObservedObject private var store = MeetingStore.shared
    @StateObject private var assistant = MeetingAssistant()
    @State private var tab: Tab = .notes
    @State private var title = ""
    @State private var confirmingDelete = false
    @State private var banner: String?
    @State private var wordFix: WordFix?
    @FocusState private var askFocused: Bool

    private var tabs: [Tab] {
        let hasMine = isLive || !meeting.userNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return Tab.allCases.filter { $0 != .mine || hasMine }
    }

    var body: some View {
        ScrollView {
            Column {
                topBar
                titleBlock
                Picker("", selection: $tab) {
                    ForEach(tabs, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: CGFloat(tabs.count) * 95)

                Group {
                    switch tab {
                    case .notes: notesBody
                    case .mine: myNotesBody
                    case .transcript: transcriptBody
                    }
                }
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)

                if let banner {
                    Label(banner, systemImage: "checkmark.circle")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                footer
                if !related.isEmpty { relatedSection }
            }
            .padding(.bottom, 70)
        }
        .safeAreaInset(edge: .bottom) { askBar }
        .onAppear { title = meeting.title }
        .onChange(of: meeting.title) { _, newValue in title = newValue }
        .sheet(item: $wordFix) { fix in
            CorrectWordSheet(heard: fix.heard) { heard, correct, remember in
                recorder.correct(heard, to: correct, in: meeting, remember: remember)
                banner = remember
                    ? "Fixed \u{201C}\(heard)\u{201D} → \u{201C}\(correct)\u{201D} and saved it to your Dictionary"
                    : "Fixed \u{201C}\(heard)\u{201D} → \u{201C}\(correct)\u{201D}"
            }
        }
        .confirmationDialog("Delete \u{201C}\(meeting.title)\u{201D}?", isPresented: $confirmingDelete) {
            Button("Delete", role: .destructive) {
                store.delete(meeting)
                route = .home
            }
        } message: {
            Text("The notes, transcript, and Markdown file are removed.")
        }
    }

    // Header

    private var topBar: some View {
        HStack(spacing: 8) {
            CircleGlassButton(symbol: "chevron.left", help: "All meetings") { route = .home }
            Spacer()
            if isLive {
                Button {
                    recorder.stop()
                } label: {
                    Label("End meeting", systemImage: "stop.fill")
                }
                .buttonStyle(.glass)
                .controlSize(.large)
            } else {
                ShareLink(item: MeetingMarkdown.render(meeting, includeTranscript: false), subject: Text(meeting.title)) {
                    Image(systemName: "square.and.arrow.up").frame(width: 18, height: 18)
                }
                .circleGlassChrome()
                .help("Share notes")
                moreMenu
            }
        }
    }

    private var moreMenu: some View {
        Menu {
            Button("Copy Notes as Markdown") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(
                    MeetingMarkdown.render(meeting, punctuation: MeetingTranscript.savedPunctuationStyle),
                    forType: .string
                )
                banner = "Copied"
            }
            Button("Fix a Word…") { wordFix = WordFix(heard: "") }
            Button("Draft Follow-up Email") { draftEmail() }
                .disabled(meeting.notes == nil)
            Button("Add Action Items to Reminders") { addReminders() }
                .disabled(actionItems.isEmpty)
            Divider()
            Button("Show in Finder") { store.revealInFinder(meeting) }
            if let file = store.markdownURL(for: meeting), MeetingExport.obsidianVault(containing: file) != nil {
                Button("Open in Obsidian") { MeetingExport.openInObsidian(file) }
            }
            Divider()
            Menu("Rewrite Notes As") {
                ForEach(MeetingTemplate.allCases, id: \.self) { template in
                    Button(template.title) { regenerate(with: template) }
                }
            }
            .disabled(meeting.segments.isEmpty)
            Button("Regenerate Notes") { regenerate(with: meeting.template) }
                .disabled(meeting.segments.isEmpty)
            Divider()
            Button("Delete Meeting…", role: .destructive) { confirmingDelete = true }
        } label: {
            Image(systemName: "ellipsis").frame(width: 18, height: 18)
        }
        .menuIndicator(.hidden)
        .circleGlassChrome()
        .fixedSize()
    }

    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("Title", text: $title)
                .textFieldStyle(.plain)
                .font(.system(size: 26, weight: .semibold))
                .onSubmit(commitTitle)
            HStack(spacing: 6) {
                chip("calendar", meeting.startedAt.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute()))
                if !meeting.attendees.isEmpty { peopleChip }
                if !isLive { chip("clock", "\(max(1, Int((meeting.duration / 60).rounded()))) min") }
                if let app = meeting.sourceApp { chip("video", app) }
                if isLive { chip("record.circle", "Recording", tint: .red) }
            }
        }
    }

    @State private var showingPeople = false

    private var peopleChip: some View {
        Button { showingPeople.toggle() } label: {
            chip("person.2", meeting.attendees.count > 2
                 ? "\(meeting.attendees.prefix(2).joined(separator: ", ")) +\(meeting.attendees.count - 2)"
                 : meeting.attendees.joined(separator: ", "))
        }
        .buttonStyle(.plain)
        .popover(isPresented: $showingPeople) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(meeting.attendees, id: \.self) { Text($0) }
            }
            .padding(14)
        }
    }

    private func chip(_ icon: String, _ text: String, tint: Color? = nil) -> some View {
        Label(text, systemImage: icon)
            .font(.callout)
            .lineLimit(1)
            .foregroundStyle(tint.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.secondary))
            .padding(.horizontal, 10)
            .frame(height: 26)
            .glassEffect(.regular, in: Capsule())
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

    // Notes

    private var actionItems: [MeetingActionItem] {
        meeting.notes?.actionItems ?? meeting.rollingState.actionItems
    }

    private var notesBody: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Part of the call couldn't be summarised, or the summary pass
            // failed: say so instead of quietly showing less.
            if let issue = meeting.notesIssue, !isLive, meeting.notes != nil {
                Label(issue, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            notesContent
        }
    }

    @ViewBuilder
    private var notesContent: some View {
        let writing = isLive && recorder.isWritingNotes
        if let notes = meeting.notes, !(writing && notes.summary.isEmpty && notes.sections.isEmpty) {
            VStack(alignment: .leading, spacing: 22) {
                if !notes.summary.isEmpty {
                    Text(notes.summary).font(.system(size: 15))
                }
                ForEach(Array(notes.sections.enumerated()), id: \.offset) { _, section in
                    bulletSection(section.heading, section.bullets)
                        .transition(.opacity)
                }
                if writing { SkeletonLines(count: 2) }
                bulletSection("Decisions", notes.decisions)
                actionList(notes.actionItems)
                bulletSection("Follow-ups", notes.followUps)
            }
            .animation(.smooth(duration: 0.25), value: notes.sections.count)
        } else if writing {
            VStack(alignment: .leading, spacing: 14) {
                Label("Writing notes on this Mac…", systemImage: "sparkles").foregroundStyle(.secondary)
                SkeletonLines(count: 5)
            }
        } else if !meeting.rollingState.isEmpty {
            VStack(alignment: .leading, spacing: 22) {
                Text(isLive ? "Live notes · updated every few minutes" : "Draft notes")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ForEach(Array(meeting.rollingState.topics.enumerated()), id: \.offset) { _, topic in
                    bulletSection(topic.title, topic.points)
                }
                bulletSection("Decisions", meeting.rollingState.decisions)
                actionList(meeting.rollingState.actionItems)
                bulletSection("Open questions", meeting.rollingState.openQuestions)
            }
        } else {
            VStack(alignment: .leading, spacing: 12) {
                Text(emptyNotesMessage).foregroundStyle(.secondary)
                if meeting.needsNotes {
                    Button("Write Notes") { regenerate(with: meeting.template) }.buttonStyle(.glass)
                }
            }
        }
    }

    private var emptyNotesMessage: String {
        if let issue = meeting.notesIssue, !isLive { return issue }
        switch meeting.status {
        case .live: return "Notes start appearing a few minutes in. Keep talking — or type in the notepad."
        case .processing: return "Writing notes…"
        case .transcriptOnly: return "Notes couldn't be written for this meeting, so only the transcript and your own notes were saved. If Apple Intelligence is turned on in System Settings, Megaphone can write them now."
        case .ready: return "Nothing was said in this meeting."
        }
    }

    /// The user's own points in full strength; AI additions quieter.
    private func bulletSection(_ title: String, _ bullets: [String]) -> some View {
        Group {
            if !bullets.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.secondary)
                    let noteLines = MeetingNotesCleanup.userNoteLines(meeting.userNotes)
                    ForEach(Array(bullets.enumerated()), id: \.offset) { _, bullet in
                        let mine = MeetingNotesCleanup.isFromUserNotes(bullet, userNoteLines: noteLines)
                        HStack(alignment: .firstTextBaseline, spacing: 9) {
                            Text("•").foregroundStyle(.tertiary)
                            Text(bullet).foregroundStyle(mine ? .primary : .secondary)
                        }
                        .font(.system(size: 14))
                    }
                }
            }
        }
    }

    private func actionList(_ items: [MeetingActionItem]) -> some View {
        Group {
            if !items.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Action items")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.secondary)
                    ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                        HStack(alignment: .firstTextBaseline, spacing: 9) {
                            Image(systemName: "circle").font(.system(size: 10)).foregroundStyle(.tertiary)
                            (item.owner.map { Text("\($0): ").fontWeight(.semibold) } ?? Text(""))
                                + Text(item.task)
                        }
                        .font(.system(size: 14))
                    }
                }
            }
        }
    }

    // My notes

    @ViewBuilder
    private var myNotesBody: some View {
        if isLive {
            TextEditor(text: $recorder.notepad)
                .font(.system(size: 14))
                .scrollContentBackground(.hidden)
                .frame(minHeight: 220)
        } else {
            Text(meeting.userNotes).font(.system(size: 14))
        }
    }

    // Transcript

    private var transcriptBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !meeting.segments.isEmpty {
                Label("Something misheard? Select it, then right-click → Correct.", systemImage: "character.cursor.ibeam")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            TranscriptLines(segments: meeting.segments, remoteLabel: meeting.label(for: .them), isLive: isLive) { wordFix = WordFix(heard: $0) }
                .equatable()
        }
    }

    // Footer, related

    private var footer: some View {
        HStack(spacing: 6) {
            Image(systemName: "lock")
            Text(isLive ? "On this Mac · audio is never saved" : "On this Mac · written by Apple Intelligence, which can make mistakes")
        }
        .font(.caption)
        .foregroundStyle(.tertiary)
        .padding(.top, 8)
    }

    private var related: [MeetingRecord] { Array(store.series(of: meeting).prefix(4)) }

    private var relatedSection: some View {
        GlassGroup(title: "Earlier in this series") {
            ForEach(Array(related.enumerated()), id: \.element.id) { index, meeting in
                if index > 0 { RowDivider() }
                MeetingRow(meeting: meeting, isLive: false) { route = .meeting(meeting.id) }
            }
        }
    }

    // Ask

    private var askBar: some View {
        VStack(spacing: 8) {
            if !assistant.answer.isEmpty || assistant.isAnswering {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(assistant.question).fontWeight(.semibold).lineLimit(1)
                        Spacer()
                        Button { assistant.clear() } label: { Image(systemName: "xmark") }
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                    }
                    if assistant.answer.isEmpty {
                        SkeletonLines(count: 2)
                    } else {
                        ScrollView {
                            Text(assistant.answer)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 220)
                    }
                }
                .padding(16)
                .frame(maxWidth: 460)
                .glassEffect(.regular, in: groupShape)
            } else if askFocused {
                HStack(spacing: 6) {
                    ForEach(["What did I commit to?", "List the decisions", "Draft a follow-up email"], id: \.self) { suggestion in
                        Button(suggestion) {
                            if suggestion.hasPrefix("Draft") {
                                draftEmail()
                            } else {
                                assistant.question = suggestion
                                assistant.ask(about: meeting)
                            }
                        }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                    }
                }
            }
            HStack(spacing: 8) {
                Image(systemName: "sparkles").foregroundStyle(.secondary)
                TextField("Ask about this meeting", text: $assistant.question)
                    .textFieldStyle(.plain)
                    .focused($askFocused)
                    .onSubmit { assistant.ask(about: meeting) }
            }
            .padding(.horizontal, 16)
            .frame(width: 460, height: 38)
            .glassEffect(.regular, in: Capsule())
        }
        .padding(.bottom, 14)
        .frame(maxWidth: .infinity)
        .animation(.smooth(duration: 0.2), value: askFocused)
    }

    // Actions

    private func regenerate(with template: MeetingTemplate) {
        var record = meeting
        record.template = template
        Task { await recorder.regenerateNotes(for: record) }
    }

    private func addReminders() {
        Task {
            do {
                let count = try await MeetingReminders.add(actionItems, from: meeting)
                banner = "Added \(count) action item\(count == 1 ? "" : "s") to Reminders"
            } catch {
                banner = error.localizedDescription
            }
        }
    }

    private func draftEmail() {
        let record = meeting
        banner = "Drafting a follow-up email…"
        Task {
            var body = ""
            do {
                for try await text in try await MeetingSummarizer.shared.streamFollowUpEmail(for: record) { body = text }
                MeetingExport.composeEmail(subject: "Follow-up: \(record.title)", body: body, attendees: record.attendees)
                banner = "Opened a draft in Mail"
            } catch {
                banner = "Couldn't draft the email: \(error.localizedDescription)"
            }
        }
    }
}

// MARK: - Settings

private struct MeetingSettingsView: View {
    @Binding var route: MeetingsView.Route
    @ObservedObject private var recorder = MeetingRecorder.shared
    @ObservedObject private var store = MeetingStore.shared
    @ObservedObject private var diarizer = MeetingDiarizerModel.shared
    @State private var calendarStatus = EKEventStore.authorizationStatus(for: .event)
    @State private var calendarAccounts: [String] = []
    @State private var copiedAgentCommand = false

    var body: some View {
        ScrollView {
            Column {
                HStack(spacing: 10) {
                    CircleGlassButton(symbol: "chevron.left", help: "Back to meetings") { route = .home }
                    Text("Meeting Settings").font(.system(size: 26, weight: .bold))
                }

                section("Meeting notes") {
                    row("Take meeting notes", detail: "Off means no call detection, notepad, or recording. Saved meetings stay.") {
                        Toggle("", isOn: $recorder.isEnabled).labelsHidden()
                    }
                }

                Group {
                    section("When a call starts") {
                        row("Action") {
                            Picker("", selection: $recorder.startMode) {
                                ForEach(MeetingRecorder.StartMode.allCases, id: \.self) { Text($0.title).tag($0) }
                            }
                            .labelsHidden()
                            .fixedSize()
                        }
                        RowDivider()
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Watch these apps")
                            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 8) {
                                ForEach(MeetingApp.defaultCatalog, id: \.id) { app in
                                    Toggle(app.displayName, isOn: Binding(
                                        get: { !recorder.disabledAppIDs.contains(app.id) },
                                        set: { on in
                                            var disabled = recorder.disabledAppIDs
                                            if on { disabled.remove(app.id) } else { disabled.insert(app.id) }
                                            recorder.disabledAppIDs = disabled
                                        }
                                    ))
                                    .toggleStyle(.checkbox)
                                }
                            }
                            Text("Browser calls (Meet, web Zoom, Teams) ask first unless a calendar event with a join link is on.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(16)
                        .disabled(recorder.startMode == .off)
                    }

                    section("During the call") {
                        row("Overlay", detail: recorder.overlayMode == .off
                            ? "Nothing on screen; the menu bar icon turns red while a meeting is recorded."
                            : "Sits in the top-right corner. The pill opens into the notepad.") {
                            Picker("", selection: $recorder.overlayMode) {
                                ForEach(MeetingRecorder.OverlayMode.allCases, id: \.self) { Text($0.title).tag($0) }
                            }
                            .labelsHidden()
                            .fixedSize()
                        }
                        RowDivider()
                        row("Live captions", detail: "Shown in the notepad. You can also turn them on from the notepad.") {
                            Toggle("", isOn: $recorder.liveCaptions).labelsHidden()
                        }
                    }

                    section("Notes") {
                        row("Template", detail: "Titles come from your calendar, otherwise from the notes. Titles you type are never changed.") {
                            Picker("", selection: Binding(
                                get: { recorder.defaultTemplate?.rawValue ?? "auto" },
                                set: { recorder.defaultTemplate = MeetingTemplate(rawValue: $0) }
                            )) {
                                Text("Automatic").tag("auto")
                                Divider()
                                ForEach(MeetingTemplate.allCases, id: \.self) { Text($0.title).tag($0.rawValue) }
                            }
                            .labelsHidden()
                            .fixedSize()
                        }
                    }

                    section("Speaker detection") {
                        row(diarizer.status == .installed ? "On — group calls are split by speaker" : "Tell who's speaking",
                            detail: "On-device (~14 MB), off by default. Your side stays “You”; in-room and remote people become named or numbered speakers instead of one “Them.” Nothing is uploaded.") {
                            switch diarizer.status {
                            case .installed:
                                Button("Remove") { diarizer.remove() }.buttonStyle(.glass)
                            case .downloading(let progress):
                                Text("\(Int(progress * 100))%").monospacedDigit().foregroundStyle(.secondary)
                            case .failed:
                                Button("Try again") { diarizer.download() }.buttonStyle(.glass)
                            case .notDownloaded:
                                Button("Download") { diarizer.download() }.buttonStyle(.glass)
                            }
                        }
                    }

                    section("Calendar") {
                        row("Use calendar events", detail: "Titles, attendees, and recurring-meeting history.") {
                            Toggle("", isOn: $recorder.useCalendar).labelsHidden()
                        }
                        RowDivider()
                        row(calendarStatus == .fullAccess ? "Connected" : "Not connected",
                            detail: calendarStatus == .fullAccess ? accountsDetail : "Google, Outlook, and iCloud calendars work once they're added in System Settings → Internet Accounts.") {
                            if calendarStatus == .notDetermined {
                                Button("Connect") {
                                    Task {
                                        _ = await MeetingCalendar.requestAccess()
                                        calendarStatus = EKEventStore.authorizationStatus(for: .event)
                                    }
                                }
                                .buttonStyle(.glass)
                            } else if calendarStatus != .fullAccess {
                                Button("Open Settings") { openPrivacy("Privacy_Calendars") }.buttonStyle(.glass)
                            } else {
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                            }
                        }
                    }

                    section("Storage") {
                        row("Notes folder", detail: store.notesFolder.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")) {
                            HStack(spacing: 6) {
                                Button("Show") { NSWorkspace.shared.open(store.notesFolder) }.buttonStyle(.glass)
                                Button("Change…", action: chooseFolder).buttonStyle(.glass)
                            }
                        }
                        RowDivider()
                        row("Include transcripts in notes files") {
                            Toggle("", isOn: $store.includeTranscriptInMarkdown).labelsHidden()
                        }
                        RowDivider()
                        row("Delete meetings after") {
                            Picker("", selection: $store.retentionDays) {
                                Text("Never").tag(0)
                                Text("30 days").tag(30)
                                Text("90 days").tag(90)
                                Text("1 year").tag(365)
                            }
                            .labelsHidden()
                            .fixedSize()
                        }
                    }

                    section("Use with Claude Code, Codex, or any agent") {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Your notes folder explains itself to agents: AGENTS.md describes the layout, index.json lists every meeting, and action-items.md and people.md roll everything up. Point your agent at the folder and ask about your meetings.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                            HStack(spacing: 8) {
                                Text(agentCommand)
                                    .font(.system(.callout, design: .monospaced))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .padding(.horizontal, 10)
                                    .frame(height: 30)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.primary.opacity(0.06)))
                                Button(copiedAgentCommand ? "Copied" : "Copy") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(agentCommand, forType: .string)
                                    copiedAgentCommand = true
                                }
                                .buttonStyle(.glass)
                            }
                        }
                        .padding(16)
                    }
                }
                .disabled(!recorder.isEnabled)
                .opacity(recorder.isEnabled ? 1 : 0.55)

                section("Permissions") {
                    row("Microphone", detail: "Hears you.") {
                        Button("Open Settings") { openPrivacy("Privacy_Microphone") }.buttonStyle(.glass)
                    }
                    RowDivider()
                    row("System audio", detail: "Hears the other side. Listed under Screen & System Audio Recording → System Audio Recording Only. Audio is never saved.") {
                        Button("Open Settings") { openPrivacy("Privacy_ScreenCapture") }.buttonStyle(.glass)
                    }
                }
            }
        }
        .onAppear { calendarAccounts = MeetingCalendar.connectedAccounts() }
        .onChange(of: calendarStatus) { _, _ in calendarAccounts = MeetingCalendar.connectedAccounts() }
    }

    private var agentCommand: String {
        "claude --add-dir \"\(store.notesFolder.path)\""
    }

    private var accountsDetail: String {
        calendarAccounts.isEmpty ? "No calendar accounts found." : calendarAccounts.joined(separator: ", ")
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        GlassGroup(title: title, alignment: .leading, content: content)
    }

    private func row<Trailing: View>(_ title: String, detail: String? = nil, @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let detail {
                    Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            trailing()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .frame(minHeight: 48)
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

/// The echo-free transcript, built into turns. Equatable on its segments so it isn't
/// recomputed on every unrelated update of the meeting page.
private struct TranscriptLines: View, Equatable {
    let segments: [MeetingSegment]
    let remoteLabel: String
    let isLive: Bool
    let onCorrect: (String) -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.isLive == rhs.isLive && lhs.remoteLabel == rhs.remoteLabel && lhs.segments.count == rhs.segments.count
            && lhs.segments.last?.id == rhs.segments.last?.id && lhs.segments.last?.text == rhs.segments.last?.text
            && lhs.segments.map(\.text) == rhs.segments.map(\.text)
    }

    var body: some View {
        let lines = MeetingTranscript.readable(segments, punctuation: MeetingTranscript.savedPunctuationStyle)
        if lines.isEmpty {
            Text(isLive ? "Listening…" : "No speech was captured.").foregroundStyle(.secondary)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                SelectableTranscript(lines: lines, remoteLabel: remoteLabel, onCorrect: onCorrect)
                if isLive {
                    Text("Listening…").font(.callout).foregroundStyle(.tertiary)
                }
            }
        }
    }
}

/// The transcript as selectable text, so a misheard word can be selected
/// and corrected from the context menu.
private struct SelectableTranscript: NSViewRepresentable {
    let lines: [MeetingSegment]
    let remoteLabel: String
    let onCorrect: (String) -> Void

    func makeNSView(context: Context) -> NSTextView {
        // TextKit 1, so the height can be measured for SwiftUI layout.
        let view = NSTextView(usingTextLayoutManager: false)
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        view.delegate = context.coordinator
        return view
    }

    func updateNSView(_ view: NSTextView, context: Context) {
        context.coordinator.onCorrect = onCorrect
        let text = Self.attributed(lines, remoteLabel: remoteLabel)
        if view.textStorage?.isEqual(to: text) == false {
            view.textStorage?.setAttributedString(text)
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSTextView, context: Context) -> CGSize? {
        guard let container = nsView.textContainer, let layout = nsView.layoutManager else { return nil }
        let width = proposal.width ?? 520
        container.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        layout.ensureLayout(for: container)
        return CGSize(width: width, height: ceil(layout.usedRect(for: container).height))
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var onCorrect: ((String) -> Void)?

        func textView(_ view: NSTextView, menu: NSMenu, for event: NSEvent, at charIndex: Int) -> NSMenu? {
            let selected = (view.string as NSString).substring(with: view.selectedRange())
                .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            guard !selected.isEmpty, selected.count <= 60, !selected.contains("\n") else { return menu }
            let item = NSMenuItem(title: "Correct \u{201C}\(selected)\u{201D}…", action: #selector(correct(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = selected
            menu.insertItem(item, at: 0)
            menu.insertItem(.separator(), at: 1)
            return menu
        }

        @objc private func correct(_ sender: NSMenuItem) {
            if let text = sender.representedObject as? String { onCorrect?(text) }
        }
    }

    private static func attributed(_ lines: [MeetingSegment], remoteLabel: String) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let header: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]
        let stamp: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular),
            .foregroundColor: NSColor.tertiaryLabelColor,
        ]
        let paragraph = NSMutableParagraphStyle()
        paragraph.paragraphSpacing = 12
        paragraph.lineSpacing = 2
        let body: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 14),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: paragraph,
        ]
        for (index, line) in lines.enumerated() {
            if index > 0 { result.append(NSAttributedString(string: "\n")) }
            result.append(NSAttributedString(string: MeetingTranscript.timestamp(line.start) + "  ", attributes: stamp))
            // A paragraph continuing the same speaker's turn shows only its
            // timestamp.
            let continues = index > 0 && lines[index - 1].speaker == line.speaker
                && lines[index - 1].speakerLabel == line.speakerLabel
            let speaker = continues ? "" : line.speakerLabel ?? (line.speaker == .me ? "You" : remoteLabel)
            result.append(NSAttributedString(string: speaker + "\n", attributes: header))
            result.append(NSAttributedString(string: line.text, attributes: body))
        }
        return result
    }
}

/// A word to fix, for the correction sheet.
private struct WordFix: Identifiable {
    let id = UUID()
    let heard: String
}

private struct CorrectWordSheet: View {
    let heard: String
    let onApply: (_ heard: String, _ correct: String, _ remember: Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var wrong = ""
    @State private var right = ""
    @State private var remember = true
    @FocusState private var focusRight: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Fix a word").font(.title3.weight(.semibold))
            Form {
                TextField("Heard", text: $wrong)
                TextField("Should be", text: $right)
                    .focused($focusRight)
                    .onSubmit(apply)
            }
            Toggle("Remember for next time", isOn: $remember)
            Text("Fixes this meeting's transcript and notes. Remembering adds it to your Dictionary, so dictation and future meetings get it right — including similar-sounding mishearings.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Fix", action: apply)
                    .keyboardShortcut(.defaultAction)
                    .disabled(wrong.trimmingCharacters(in: .whitespaces).isEmpty || right.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(22)
        .frame(width: 380)
        .onAppear {
            wrong = heard
            right = heard
            focusRight = true
        }
    }

    private func apply() {
        let wrong = wrong.trimmingCharacters(in: .whitespacesAndNewlines)
        let right = right.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wrong.isEmpty, !right.isEmpty, wrong != right else { return }
        onApply(wrong, right, remember)
        dismiss()
    }
}
