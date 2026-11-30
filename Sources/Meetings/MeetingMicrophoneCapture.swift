import AVFoundation
import CoreAudio
import Foundation
import os

private let meetingMicLog = OSLog(subsystem: "com.kuberwastaken.megaphone", category: "MeetingMic")

/// The user's side of a meeting: a microphone stream for the "You" track.
///
/// Runs its own `AVAudioEngine`, separate from dictation's capture session, so
/// hold-to-talk dictation keeps working during a call. Honors the microphone
/// picked in Settings by pointing the engine's input unit at that device.
final class MeetingMicrophoneCapture {
    private let engine = AVAudioEngine()
    private var running = false

    /// Called with each captured buffer (already copied; safe to keep) on the
    /// audio thread.
    var onBuffer: ((AVAudioPCMBuffer) -> Void)?

    func start(deviceUID: String?) throws {
        guard !running else { return }
        let input = engine.inputNode
        if let deviceUID, deviceUID != "default", !deviceUID.isEmpty,
           let deviceID = Self.audioDeviceID(forUID: deviceUID),
           let unit = input.audioUnit {
            var device = deviceID
            let status = AudioUnitSetProperty(
                unit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &device,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
            if status != noErr {
                os_log(.error, log: meetingMicLog, "could not select mic %{public}@ (%d); using default", deviceUID, status)
            }
        }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw NSError(domain: "MeetingMicrophoneCapture", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "No microphone input is available."])
        }
        input.installTap(onBus: 0, bufferSize: 4_096, format: format) { [weak self] buffer, _ in
            guard let copy = buffer.meetingCopy() else { return }
            self?.onBuffer?(copy)
        }
        engine.prepare()
        try engine.start()
        running = true
        os_log(.info, log: meetingMicLog, "meeting mic started at %.0f Hz", format.sampleRate)
    }

    func stop() {
        guard running else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        running = false
    }

    /// Core Audio device for an `AVCaptureDevice.uniqueID` (they are the same
    /// UID on macOS).
    static func audioDeviceID(forUID uid: String) -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfUID = uid as CFString
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = withUnsafePointer(to: &cfUID) { uidPointer in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                UInt32(MemoryLayout<CFString>.size),
                uidPointer,
                &size,
                &deviceID
            )
        }
        return status == noErr && deviceID != kAudioObjectUnknown ? deviceID : nil
    }
}
