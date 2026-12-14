import AppKit
import Foundation
import os

private let meetingStoreLog = OSLog(subsystem: "com.kuberwastaken.megaphone", category: "MeetingStore")

/// Every saved meeting, with no setup from the user.
///
/// Each meeting is a JSON record in Application Support (the source of truth)
/// mirrored to a Markdown file in the notes folder, organized as
/// `YYYY/MM Month/YYYY-MM-DD HHmm Title.md`. When the AI title arrives after a
/// call the Markdown file is renamed to match; the JSON record never moves.
@MainActor
final class MeetingStore: ObservableObject {
    static let shared = MeetingStore()

    @Published private(set) var meetings: [MeetingRecord] = []

    private static let notesFolderKey = "meeting_notes_folder"
    static let markdownTranscriptKey = "meetings_markdown_transcript"
    static let retentionDaysKey = "meetings_retention_days"

    /// Include the full transcript at the end of each Markdown file.
    var includeTranscriptInMarkdown: Bool {
        get { UserDefaults.standard.object(forKey: Self.markdownTranscriptKey) as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.markdownTranscriptKey)
            objectWillChange.send()
            for record in meetings { save(record) }
        }
    }

    /// Delete meetings older than this many days; 0 keeps everything.
    var retentionDays: Int {
        get { UserDefaults.standard.integer(forKey: Self.retentionDaysKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.retentionDaysKey)
            objectWillChange.send()
            pruneExpired()
        }
    }

    func pruneExpired() {
        guard retentionDays > 0 else { return }
        let cutoff = Date().addingTimeInterval(-Double(retentionDays) * 86_400)
        for record in meetings where record.startedAt < cutoff && record.status != .live {
            delete(record)
        }
    }

    /// Everyone who has been in a meeting, most frequent first.
    var people: [String] {
        var counts: [String: Int] = [:]
        for name in meetings.flatMap(\.attendees) { counts[name, default: 0] += 1 }
        return counts.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }.map(\.key)
    }

    private let recordsFolder: URL
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()
    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    init(recordsFolder: URL? = nil) {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        self.recordsFolder = recordsFolder ?? base.appendingPathComponent(AppName.displayName).appendingPathComponent("Meetings")
        try? FileManager.default.createDirectory(at: self.recordsFolder, withIntermediateDirectories: true)
        load()
    }

    /// Where Markdown notes go. Defaults to `~/Documents/<App> Meetings`.
    var notesFolder: URL {
        get {
            if let path = UserDefaults.standard.string(forKey: Self.notesFolderKey), !path.isEmpty {
                return URL(fileURLWithPath: path, isDirectory: true)
            }
            let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            return documents.appendingPathComponent("\(AppName.displayName) Meetings", isDirectory: true)
        }
        set {
            UserDefaults.standard.set(newValue.path, forKey: Self.notesFolderKey)
            objectWillChange.send()
            // Re-home every Markdown file under the new folder.
            for record in meetings { save(record) }
        }
    }

    // MARK: Loading

    private func load() {
        let files = (try? FileManager.default.contentsOfDirectory(at: recordsFolder, includingPropertiesForKeys: nil)) ?? []
        meetings = files
            .filter { $0.pathExtension == "json" }
            .compactMap { url in
                do {
                    return try decoder.decode(MeetingRecord.self, from: Data(contentsOf: url))
                } catch {
                    os_log(.error, log: meetingStoreLog, "skipping unreadable meeting %{public}@: %{public}@",
                           url.lastPathComponent, error.localizedDescription)
                    return nil
                }
            }
            .sorted { $0.startedAt > $1.startedAt }
        pruneExpired()
        if !meetings.isEmpty { scheduleLibraryIndex() }
    }

    // MARK: Saving

    /// Writes the record and its Markdown mirror. Safe to call repeatedly
    /// while a meeting is live (the recorder saves on a 30-second heartbeat
    /// and after every rolling update).
    func save(_ record: MeetingRecord) {
        var record = record
        let existing = meetings.firstIndex(where: { $0.id == record.id })
        let relative = MeetingOrganizer.relativePath(title: record.title, startedAt: record.startedAt)
        let markdownURL = notesFolder.appendingPathComponent(relative)
        do {
            try FileManager.default.createDirectory(at: markdownURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let oldPath = existing.flatMap { meetings[$0].markdownPath } ?? record.markdownPath
            if let oldPath, oldPath != relative {
                // Title changed (AI title, or the user renamed it): move the file.
                try? FileManager.default.removeItem(at: notesFolder.appendingPathComponent(oldPath))
                removeEmptyFolders(above: notesFolder.appendingPathComponent(oldPath))
            }
            record.markdownPath = relative
            try MeetingMarkdown.render(record, includeTranscript: includeTranscriptInMarkdown,
                                       punctuation: MeetingTranscript.savedPunctuationStyle)
                .write(to: markdownURL, atomically: true, encoding: .utf8)
            try encoder.encode(record).write(to: recordURL(record.id), options: .atomic)
        } catch {
            os_log(.error, log: meetingStoreLog, "could not save meeting: %{public}@", error.localizedDescription)
        }
        if let existing {
            meetings[existing] = record
        } else {
            meetings.insert(record, at: 0)
            meetings.sort { $0.startedAt > $1.startedAt }
        }
        searchCache[record.id] = nil
        scheduleLibraryIndex()
    }

    func delete(_ record: MeetingRecord) {
        try? FileManager.default.removeItem(at: recordURL(record.id))
        if let path = record.markdownPath {
            let url = notesFolder.appendingPathComponent(path)
            try? FileManager.default.removeItem(at: url)
            removeEmptyFolders(above: url)
        }
        meetings.removeAll { $0.id == record.id }
        searchCache[record.id] = nil
        scheduleLibraryIndex()
    }

    // MARK: Agent-readable index

    private var indexWork: DispatchWorkItem?

    /// Rewrites AGENTS.md, CLAUDE.md, index.json, index.md, action-items.md,
    /// and people.md at the root of the notes folder, a moment after the last
    /// change (live meetings save often).
    private func scheduleLibraryIndex() {
        indexWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.writeLibraryIndex() }
        indexWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    private func writeLibraryIndex() {
        let records = MeetingLibraryIndex.newestFirst(meetings)
        let files: [String: String] = [
            "AGENTS.md": MeetingLibraryIndex.agentsMarkdown + "\n",
            "CLAUDE.md": MeetingLibraryIndex.claudeMarkdown + "\n",
            "index.json": MeetingLibraryIndex.json(records),
            "index.md": MeetingLibraryIndex.indexMarkdown(records),
            "action-items.md": MeetingLibraryIndex.actionItemsMarkdown(records),
            "people.md": MeetingLibraryIndex.peopleMarkdown(records),
        ]
        let folder = notesFolder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (name, contents) in files {
            let url = folder.appendingPathComponent(name)
            if (try? String(contentsOf: url, encoding: .utf8)) == contents { continue }
            try? contents.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    func markdownURL(for record: MeetingRecord) -> URL? {
        record.markdownPath.map { notesFolder.appendingPathComponent($0) }
    }

    func revealInFinder(_ record: MeetingRecord) {
        if let url = markdownURL(for: record), FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(notesFolder)
        }
    }

    // MARK: Browsing

    /// Lowercased search text per meeting, built on first search and dropped
    /// when the meeting changes (transcripts make it large).
    private var searchCache: [UUID: String] = [:]

    /// Case-insensitive search over titles, notes, people, and transcripts.
    func search(_ query: String) -> [MeetingRecord] {
        let terms = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard !terms.isEmpty else { return meetings }
        return meetings.filter { record in
            let haystack = searchCache[record.id] ?? {
                let text = Self.searchableText(record)
                searchCache[record.id] = text
                return text
            }()
            return terms.allSatisfy(haystack.contains)
        }
    }

    /// Other meetings in the same recurring series, newest first.
    func series(of record: MeetingRecord) -> [MeetingRecord] {
        guard let key = record.seriesKey else { return [] }
        return meetings.filter { $0.seriesKey == key && $0.id != record.id }
    }

    static func searchableText(_ record: MeetingRecord) -> String {
        var parts = [record.title, record.userNotes, record.sourceApp ?? "", record.calendarEventTitle ?? ""]
        parts += record.attendees
        parts += record.notes?.allText ?? []
        parts += record.segments.map(\.text)
        return parts.joined(separator: "\n").lowercased()
    }

    // MARK: Files

    private func recordURL(_ id: UUID) -> URL {
        recordsFolder.appendingPathComponent("\(id.uuidString).json")
    }

    private func removeEmptyFolders(above url: URL) {
        var folder = url.deletingLastPathComponent()
        while folder.path.hasPrefix(notesFolder.path), folder.standardizedFileURL != notesFolder.standardizedFileURL {
            let contents = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            guard contents.filter({ $0 != ".DS_Store" }).isEmpty else { return }
            try? FileManager.default.removeItem(at: folder)
            folder = folder.deletingLastPathComponent()
        }
    }
}
