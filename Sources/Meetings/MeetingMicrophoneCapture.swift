import AVFoundation
import CoreAudio
import Foundation
import os

private let meetingMicLog = OSLog(subsystem: "com.kuberwastaken.megaphone", category: "MeetingMic")

/// The user's side of a meeting: a microphone stream for the "You" track.
///
/// Runs its own `AVAudioEngine`, separate from dictation's capture session, so
/// hold-to-talk dictation keeps working during a call. Honors the microphone
/// picked in Settings.
///
/// A meeting outlives a lot of audio-routing churn. Plugging in AirPods or a
/// headset mid-call switches the default input device, and `AVAudioEngine`
/// does *not* follow it on its own — its input node stays on the device it was
/// built with, which then goes silent. Earlier this killed the mic for the
/// rest of the meeting. Now every rebuild re-points the engine at the current
/// device, and a rebuild is triggered three ways: the engine's configuration
/// changed, the default input device changed, or a watchdog saw the tap go
/// quiet (an idle mic still delivers buffers, so no buffers at all means the
/// tap died, not that the user stopped talking).
///
/// The engine is single-threaded: one serial queue owns it and every rebuild.
/// A separate tiny lock guards only `lastBufferAt`, which the audio thread
/// touches, so no lock is ever held across a Core Audio call.
final class MeetingMicrophoneCapture {
    // Recreated on each (re)configure: an AVAudioEngine that was started on one
    // input device does not re-bind to a different one, so switching devices
    // means a fresh engine.
    private var engine = AVAudioEngine()
    private let queue = DispatchQueue(label: "com.kuberwastaken.megaphone.meeting-mic")
    /// Rebuild count, for tests.
    private(set) var configureCount = 0

    private var running = false
    private var lastConfiguredAt = Date.distantPast

    private let bufferClock = NSLock()
    private var lastBufferAt = Date()

    private var configObserver: NSObjectProtocol?
    private var defaultDeviceListener: AudioObjectPropertyListenerBlock?
    private var watchdog: DispatchSourceTimer?

    /// Called with each captured buffer (already copied; safe to keep) and
    /// the host time of its first sample when the engine supplies one, on
    /// the audio thread.
    var onBuffer: ((AVAudioPCMBuffer, UInt64?) -> Void)?

    /// `deviceUID` is accepted for call-site compatibility but ignored: meeting
    /// capture always follows the system default input (the mic the call uses).
    func start(deviceUID: String?) {
        queue.async { [self] in
            guard !running else { return }
            running = true
            configure(reason: "start")
            // Even if the first attempt failed (hardware settling), the
            // watchdog and listeners below bring the mic up shortly.
            installDefaultInputListener()
            startWatchdog()
        }
    }

    func stop() {
        queue.sync { [self] in
            guard running else { return }
            running = false
            watchdog?.cancel(); watchdog = nil
            if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
            configObserver = nil
            removeDefaultInputListener()
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
    }

    // MARK: Engine (always on `queue`)

    /// (Re)builds the tap and starts the engine on the current device. Safe to
    /// call repeatedly; retries briefly if the hardware is still settling.
    private func configure(reason: String) {
        guard running else { return }
        configureCount += 1
        // Tear the old engine down completely and start from a fresh one.
        if let configObserver { NotificationCenter.default.removeObserver(configObserver); self.configObserver = nil }
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        engine = AVAudioEngine()

        for attempt in 1...5 {
            // A fresh engine binds to the current system default input and
            // reads its native format. The device is deliberately *not* forced:
            // on a call the user talks into whatever mic the call uses, which
            // is the default, and forcing a specific device while the node's
            // format is still the previous device's (e.g. Bluetooth's 16 kHz)
            // makes the engine fail to start.
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            if format.sampleRate > 0, format.channelCount > 0 {
                // `format: nil` makes the tap adopt the node's own current
                // format, so it can't mismatch — passing an explicit format
                // throws an uncatchable exception when the device changed.
                input.installTap(onBus: 0, bufferSize: 4_096, format: nil) { [weak self] buffer, when in
                    guard let self else { return }
                    self.bufferClock.lock(); self.lastBufferAt = Date(); self.bufferClock.unlock()
                    if let copy = buffer.meetingCopy() { self.onBuffer?(copy, when.isHostTimeValid ? when.hostTime : nil) }
                }
                engine.prepare()
                do {
                    try engine.start()
                    bufferClock.lock(); lastBufferAt = Date(); bufferClock.unlock()
                    lastConfiguredAt = Date()
                    installConfigObserver()
                    os_log(.info, log: meetingMicLog, "mic running (%{public}@) at %.0f Hz, %d ch",
                           reason, format.sampleRate, format.channelCount)
                    return
                } catch {
                    engine.inputNode.removeTap(onBus: 0)
                    os_log(.error, log: meetingMicLog, "mic start failed (%{public}@) attempt %d: %{public}@",
                           reason, attempt, error.localizedDescription)
                }
            }
            Thread.sleep(forTimeInterval: 0.2)  // let the hardware settle
        }
        os_log(.error, log: meetingMicLog, "mic could not start (%{public}@); watchdog will retry", reason)
    }

    private func rebuild(reason: String) {
        queue.async { [self] in
            guard running, Date().timeIntervalSince(lastConfiguredAt) > 0.6 else { return }
            configure(reason: reason)
        }
    }

    // MARK: Triggers

    private func installConfigObserver() {
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            self?.rebuild(reason: "configuration change")
        }
    }

    private func startWatchdog() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 2, repeating: 2)
        timer.setEventHandler { [weak self] in
            guard let self, self.running else { return }
            self.bufferClock.lock(); let silentFor = Date().timeIntervalSince(self.lastBufferAt); self.bufferClock.unlock()
            if silentFor > 4, Date().timeIntervalSince(self.lastConfiguredAt) > 4 {
                os_log(.info, log: meetingMicLog, "mic silent for %.0fs; rebuilding", silentFor)
                self.configure(reason: "silent tap")
            }
        }
        timer.resume()
        watchdog = timer
    }

    private func installDefaultInputListener() {
        var address = Self.defaultInputAddress
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.rebuild(reason: "default input changed")
        }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, block) == noErr {
            defaultDeviceListener = block
        }
    }

    private func removeDefaultInputListener() {
        guard let block = defaultDeviceListener else { return }
        var address = Self.defaultInputAddress
        AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, block)
        defaultDeviceListener = nil
    }

    // MARK: Core Audio helpers

    private static let defaultInputAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultInputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )

}
