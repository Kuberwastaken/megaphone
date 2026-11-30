// MeetingActivityMonitor.swift — Megaphone
//
// Decides "a call is in progress, in app X" from two cheap, permission-free signals:
//   (a) Core Audio process objects: which other app currently has the microphone open (and
//       whether it is also playing audio), and
//   (b) IOKit power assertions per process: call apps hold recognizably named display/idle-sleep
//       assertions during calls.
// Per app kind:
//   .native      Zoom, Teams, Webex, FaceTime → mic OR matching assertion
//   .weakNative  Slack huddles, Discord       → mic AND output together (voice clips are input-only)
//   .browser     Chrome/Safari/Arc/Edge/Firefox/Brave → mic only
// Debounced: started after N consecutive positive polls, ended after M negative polls.
//
// Adapted in part from meeting-transcriber (MIT, © 2025 pasrom) and Muesli (MIT, © 2026 Pranav
// Hari). See THIRD_PARTY_NOTICES.md.

import AppKit
import CoreAudio
import Foundation
import IOKit.pwr_mgt
import os

private let meetingActivityLog = Logger(subsystem: "com.kuberwastaken.megaphone", category: "MeetingActivity")

// MARK: - Catalog

struct MeetingApp: Hashable, CustomStringConvertible {
    enum Kind { case native, weakNative, browser }

    let id: String
    let displayName: String
    let kind: Kind
    /// Main bundle IDs; "<id>.*" helpers also match when `matchesHelperBundles` is set.
    let bundleIDs: [String]
    var matchesHelperBundles = true
    /// IOPM "Process Name" values, used only when a pid can't be mapped to a bundle ID.
    var processNames: [String] = []
    /// Lower-case substrings of an assertion name that mean "in a call".
    var assertionKeywords: [String] = []
    /// Assertion types that count even without a keyword.
    var assertionTypes: [String] = []

    var isBrowser: Bool { kind == .browser }
    var description: String { displayName }
    static func == (lhs: MeetingApp, rhs: MeetingApp) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }

    func matchesAssertion(name: String, type: String) -> Bool {
        let lowered = name.lowercased()
        return assertionKeywords.contains { lowered.contains($0) } || assertionTypes.contains(type)
    }
}

extension MeetingApp {
    static let zoom = MeetingApp(
        id: "zoom", displayName: "Zoom", kind: .native, bundleIDs: ["us.zoom.xos"],
        processNames: ["zoom.us"],
        assertionKeywords: ["zoom"],
        assertionTypes: ["PreventUserIdleDisplaySleep", "NoDisplaySleepAssertion"])

    static let teams = MeetingApp(
        id: "teams", displayName: "Microsoft Teams", kind: .native,
        bundleIDs: ["com.microsoft.teams2", "com.microsoft.teams"],
        processNames: ["MSTeams", "Microsoft Teams", "Microsoft Teams WebView",
                       "Microsoft Teams (work or school)", "Microsoft Teams classic"],
        // Keyword only: the Teams WebView holds a display-sleep wake lock outside calls.
        assertionKeywords: ["call in progress"])

    static let webex = MeetingApp(
        id: "webex", displayName: "Webex", kind: .native,
        bundleIDs: ["Cisco-Systems.Spark", "com.cisco.webexmeetingsapp", "com.webex.meetingmanager"],
        processNames: ["Webex", "Cisco Webex Meetings", "Meeting Center"],
        assertionKeywords: ["webex", "on a call"])

    static let slack = MeetingApp(id: "slack", displayName: "Slack", kind: .weakNative,
                                  bundleIDs: ["com.tinyspeck.slackmacgap"])

    /// FaceTime audio is owned by the conferencing daemon, not the app.
    static let faceTime = MeetingApp(id: "facetime", displayName: "FaceTime", kind: .native,
                                     bundleIDs: ["com.apple.FaceTime", "com.apple.avconferenced"],
                                     matchesHelperBundles: false)

    static let discord = MeetingApp(id: "discord", displayName: "Discord", kind: .weakNative,
                                    bundleIDs: ["com.hnc.Discord"])

    private static func browser(_ id: String, _ name: String, _ bundleID: String) -> MeetingApp {
        MeetingApp(id: id, displayName: name, kind: .browser, bundleIDs: [bundleID],
                   assertionKeywords: ["webrtc", "peerconnection"])
    }

    static let chrome = browser("chrome", "Google Chrome", "com.google.Chrome")
    static let safari = browser("safari", "Safari", "com.apple.Safari")
    static let arc = browser("arc", "Arc", "company.thebrowser.Browser")
    static let edge = browser("edge", "Microsoft Edge", "com.microsoft.edgemac")
    static let firefox = browser("firefox", "Firefox", "org.mozilla.firefox")
    static let brave = browser("brave", "Brave", "com.brave.Browser")

    static let defaultCatalog: [MeetingApp] = [
        zoom, teams, webex, slack, faceTime, discord,
        chrome, safari, arc, edge, firefox, brave,
    ]
}

// MARK: - Evidence

struct CallEvidence {
    let app: MeetingApp
    var microphonePIDs: Set<pid_t> = []
    var outputPIDs: Set<pid_t> = []
    var powerAssertions: [String] = []

    var indicatesCall: Bool {
        switch app.kind {
        case .native: return !microphonePIDs.isEmpty || !powerAssertions.isEmpty
        case .weakNative: return !microphonePIDs.isEmpty && !outputPIDs.isEmpty
        case .browser: return !microphonePIDs.isEmpty
        }
    }
}

// MARK: - Monitor

final class MeetingActivityMonitor {
    struct Configuration {
        var apps: [MeetingApp] = MeetingApp.defaultCatalog
        var pollInterval: TimeInterval = 2.0
        /// ~10 s of continuous evidence before a call counts: filters pre-join mic previews,
        /// device switches, and notification blips.
        var startAfterPositivePolls = 5
        /// ~10 s grace: call apps briefly release the mic when the user changes devices.
        var endAfterNegativePolls = 5
        /// Use the private libSystem responsibility lookup to attribute helper processes
        /// (WebKit GPU, Firefox plugin-container) to their app.
        var attributeHelpersViaResponsibility = true
    }

    struct AudioProcessSnapshot {
        let pid: pid_t
        let bundleID: String?
        let isRunningInput: Bool
        let isRunningOutput: Bool
    }

    struct PowerAssertionSnapshot {
        let pid: pid_t
        let processName: String
        let name: String
        let type: String
    }

    /// Delivered on the main queue.
    var onCallStarted: ((MeetingApp) -> Void)?
    var onCallEnded: ((MeetingApp) -> Void)?

    private struct Track {
        var positives = 0
        var negatives = 0
        var active = false
        var app: MeetingApp?
    }

    private let config: Configuration
    private let queue = DispatchQueue(label: "com.kuberwastaken.megaphone.meeting-activity", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var tracks: [String: Track] = [:]
    /// Apps the user said "not now" to; no new prompt until this time.
    private var snoozedUntil: [String: Date] = [:]

    private let exactBundleIndex: [String: MeetingApp]
    private let helperPrefixIndex: [(prefix: String, app: MeetingApp)]
    private let processNameIndex: [String: MeetingApp]
    private let anyAssertionKeywords: [String]
    private let anyAssertionTypes: Set<String>
    private let ownPID = ProcessInfo.processInfo.processIdentifier
    private let ownBundleID = Bundle.main.bundleIdentifier?.lowercased()

    init(configuration: Configuration = Configuration()) {
        self.config = configuration
        var exact: [String: MeetingApp] = [:]
        var prefixes: [(prefix: String, app: MeetingApp)] = []
        var names: [String: MeetingApp] = [:]
        for app in configuration.apps {
            for bundleID in app.bundleIDs {
                let lowered = bundleID.lowercased()
                if exact[lowered] == nil { exact[lowered] = app }
                if app.matchesHelperBundles { prefixes.append((prefix: lowered + ".", app: app)) }
            }
            for name in app.processNames where names[name] == nil { names[name] = app }
        }
        exactBundleIndex = exact
        helperPrefixIndex = prefixes
        processNameIndex = names
        anyAssertionKeywords = configuration.apps.flatMap(\.assertionKeywords)
        anyAssertionTypes = Set(configuration.apps.flatMap(\.assertionTypes))
    }

    deinit { timer?.cancel() }

    func start() {
        queue.async { [weak self] in
            guard let self, self.timer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now(), repeating: self.config.pollInterval, leeway: .milliseconds(500))
            timer.setEventHandler { [weak self] in self?.poll() }
            timer.resume()
            self.timer = timer
        }
    }

    /// Stops polling and forgets state without firing `onCallEnded`.
    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.timer?.cancel()
            self.timer = nil
            self.tracks.removeAll()
        }
    }

    /// Don't announce this app again for a while (the user dismissed the prompt).
    func snooze(_ app: MeetingApp, for interval: TimeInterval = 10 * 60) {
        queue.async { [weak self] in self?.snoozedUntil[app.id] = Date().addingTimeInterval(interval) }
    }

    // MARK: Debounce

    private func poll() {
        let detected = detectNow()
        var started: [MeetingApp] = []
        var ended: [MeetingApp] = []

        for id in Set(tracks.keys).union(detected.keys) {
            var track = tracks[id] ?? Track()
            if let evidence = detected[id] {
                track.positives += 1
                track.negatives = 0
                track.app = evidence.app
                if !track.active, track.positives >= config.startAfterPositivePolls {
                    track.active = true
                    if (snoozedUntil[id] ?? .distantPast) < Date() {
                        started.append(evidence.app)
                        meetingActivityLog.info("Call started in \(evidence.app.displayName, privacy: .public)")
                    }
                }
            } else {
                track.negatives += 1
                track.positives = 0
                if track.active, track.negatives >= config.endAfterNegativePolls {
                    track.active = false
                    if let app = track.app { ended.append(app) }
                }
            }
            tracks[id] = (track.active || track.positives > 0) ? track : nil
        }

        guard !started.isEmpty || !ended.isEmpty else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            ended.forEach { self.onCallEnded?($0) }
            started.forEach { self.onCallStarted?($0) }
        }
    }

    // MARK: Detection (one undebounced sample)

    func detectNow() -> [String: CallEvidence] {
        var cache: [pid_t: MeetingApp?] = [:]
        var bundleIDByPID: [pid_t: String] = [:]
        var evidence: [String: CallEvidence] = [:]

        for process in Self.audioProcesses() {
            if let bundleID = process.bundleID { bundleIDByPID[process.pid] = bundleID }
            guard process.isRunningInput || process.isRunningOutput,
                  let app = resolveApp(pid: process.pid, bundleID: process.bundleID, cache: &cache) else { continue }
            if process.isRunningInput {
                evidence[app.id, default: CallEvidence(app: app)].microphonePIDs.insert(process.pid)
            }
            if process.isRunningOutput {
                evidence[app.id, default: CallEvidence(app: app)].outputPIDs.insert(process.pid)
            }
        }

        for assertion in Self.powerAssertions() where assertion.pid != ownPID && couldMatchAnyApp(assertion) {
            let bundleID = bundleIDByPID[assertion.pid]
                ?? NSRunningApplication(processIdentifier: assertion.pid)?.bundleIdentifier
            guard let app = resolveApp(pid: assertion.pid, bundleID: bundleID, cache: &cache)
                    ?? processNameIndex[assertion.processName],
                  app.matchesAssertion(name: assertion.name, type: assertion.type) else { continue }
            evidence[app.id, default: CallEvidence(app: app)].powerAssertions.append("\(assertion.type): \(assertion.name)")
        }

        return evidence.filter { $0.value.indicatesCall }
    }

    private func couldMatchAnyApp(_ assertion: PowerAssertionSnapshot) -> Bool {
        if anyAssertionTypes.contains(assertion.type) { return true }
        let lowered = assertion.name.lowercased()
        return anyAssertionKeywords.contains { lowered.contains($0) }
    }

    private func resolveApp(pid: pid_t, bundleID: String?, cache: inout [pid_t: MeetingApp?]) -> MeetingApp? {
        if let cached = cache[pid] { return cached }
        let app = uncachedApp(pid: pid, bundleID: bundleID)
        cache[pid] = .some(app)
        return app
    }

    private func uncachedApp(pid: pid_t, bundleID: String?) -> MeetingApp? {
        guard pid != ownPID else { return nil }
        if let bundleID, let app = catalogApp(forBundleID: bundleID) { return app }
        // Helper / XPC service: attribute it to the app macOS holds responsible for it.
        if config.attributeHelpersViaResponsibility,
           let owner = ResponsibleProcess.owner(of: pid), owner != pid, owner != ownPID,
           let ownerBundleID = NSRunningApplication(processIdentifier: owner)?.bundleIdentifier {
            return catalogApp(forBundleID: ownerBundleID)
        }
        // Without the lookup, WebKit's GPU process holding the mic most likely means Safari.
        if bundleID == "com.apple.WebKit.GPU",
           !(config.attributeHelpersViaResponsibility && ResponsibleProcess.isAvailable),
           !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Safari").isEmpty {
            return catalogApp(forBundleID: "com.apple.Safari")
        }
        return nil
    }

    private func catalogApp(forBundleID bundleID: String) -> MeetingApp? {
        let lowered = bundleID.lowercased()
        guard lowered != ownBundleID else { return nil }
        if let app = exactBundleIndex[lowered] { return app }
        return helperPrefixIndex.first { lowered.hasPrefix($0.prefix) }?.app
    }

    // MARK: Core Audio process objects

    static func audioProcesses() -> [AudioProcessSnapshot] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var objectIDs = [AudioObjectID](repeating: AudioObjectID(kAudioObjectUnknown),
                                        count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &objectIDs) == noErr else { return [] }
        let count = Int(size) / MemoryLayout<AudioObjectID>.size

        return objectIDs.prefix(count).compactMap { objectID -> AudioProcessSnapshot? in
            guard let pid = int32Property(objectID, kAudioProcessPropertyPID), pid > 0 else { return nil }
            let bundleID = stringProperty(objectID, kAudioProcessPropertyBundleID)
            return AudioProcessSnapshot(
                pid: pid,
                bundleID: (bundleID?.isEmpty ?? true) ? nil : bundleID,
                isRunningInput: (uint32Property(objectID, kAudioProcessPropertyIsRunningInput) ?? 0) != 0,
                isRunningOutput: (uint32Property(objectID, kAudioProcessPropertyIsRunningOutput) ?? 0) != 0)
        }
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector,
                                   mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    private static func uint32Property(_ objectID: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var propertyAddress = address(selector)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(objectID, &propertyAddress, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func int32Property(_ objectID: AudioObjectID, _ selector: AudioObjectPropertySelector) -> Int32? {
        var propertyAddress = address(selector)
        var value: Int32 = 0
        var size = UInt32(MemoryLayout<Int32>.size)
        return AudioObjectGetPropertyData(objectID, &propertyAddress, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func stringProperty(_ objectID: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var propertyAddress = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(objectID, &propertyAddress, 0, nil, &size, &value) == noErr,
              let retained = value else { return nil }
        return retained.takeRetainedValue() as String
    }

    // MARK: IOKit power assertions

    static func powerAssertions() -> [PowerAssertionSnapshot] {
        var byProcess: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&byProcess) == kIOReturnSuccess, let raw = byProcess else { return [] }
        let dictionary = raw.takeRetainedValue() as NSDictionary
        var result: [PowerAssertionSnapshot] = []
        for (key, value) in dictionary {
            guard let pid = (key as? NSNumber)?.int32Value,
                  let assertions = value as? [[String: Any]] else { continue }
            for assertion in assertions {
                result.append(PowerAssertionSnapshot(
                    pid: pid,
                    processName: assertion["Process Name"] as? String ?? "",
                    name: assertion["AssertName"] as? String ?? "",
                    type: assertion["AssertType"] as? String ?? ""))
            }
        }
        return result
    }
}

// MARK: - Responsibility (private libSystem symbol, optional)

/// `responsibility_get_pid_responsible_for_pid` is exported by libSystem but in no public header;
/// it attributes helper activity (com.apple.WebKit.GPU → Safari). Resolved with dlsym; a missing
/// symbol simply disables helper attribution.
private enum ResponsibleProcess {
    private typealias Lookup = @convention(c) (pid_t) -> pid_t

    private static let lookup: Lookup? = {
        guard let handle = dlopen(nil, RTLD_NOW),
              let symbol = dlsym(handle, "responsibility_get_pid_responsible_for_pid") else { return nil }
        return unsafeBitCast(symbol, to: Lookup.self)
    }()

    static var isAvailable: Bool { lookup != nil }

    static func owner(of pid: pid_t) -> pid_t? {
        guard let lookup else { return nil }
        let owner = lookup(pid)
        return owner > 0 ? owner : nil
    }
}
