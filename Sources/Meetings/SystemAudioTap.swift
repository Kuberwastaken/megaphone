// SystemAudioTap.swift — Megaphone
//
// Captures everything macOS plays (every process except Megaphone) through a Core Audio
// process tap inside a private, tap-only aggregate device, and delivers Float32
// AVAudioPCMBuffers in the tap's native layout on a background queue.
//
//   CATapDescription(stereoGlobalTapButExcludeProcesses:) → AudioHardwareCreateProcessTap
//   → AudioHardwareCreateAggregateDevice (tap list only, private, tap auto-start OFF)
//   → AudioDeviceCreateIOProcIDWithBlock → AudioDeviceStart
//
// Format discovery: kAudioTapPropertyFormat on the tap, cross-checked against the aggregate's
// nominal sample rate (the clock the IOProc actually runs on; the aggregate wins on
// disagreement), and followed live through property listeners (e.g. Bluetooth falling back to
// HFP). Every buffer carries its own `format`.
//
// Adapted in part from Muesli (MIT, © 2026 Pranav Hari) and meeting-transcriber (MIT, © 2025
// pasrom); API sequence as documented by AudioCap (BSD-2-Clause, © 2024 Guilherme Rambo).
// See THIRD_PARTY_NOTICES.md.

import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation
import os

private let tapLog = Logger(subsystem: "com.kuberwastaken.megaphone", category: "SystemAudioTap")

enum SystemAudioTapError: Error, LocalizedError {
    case alreadyRunning
    case tapCreationFailed(OSStatus)
    case tapFormatUnreadable(OSStatus)
    case unsupportedTapFormat
    case aggregateDeviceCreationFailed(OSStatus)
    case ioProcCreationFailed(OSStatus)
    case deviceStartFailed(OSStatus)

    var errorDescription: String? {
        switch self {
        case .alreadyRunning: return "System audio capture is already running."
        case .tapCreationFailed(let status): return "Couldn't create the audio tap (\(SystemAudioTap.explain(status)))."
        case .tapFormatUnreadable(let status): return "Couldn't read the tap format (\(SystemAudioTap.explain(status)))."
        case .unsupportedTapFormat: return "The system audio format isn't supported."
        case .aggregateDeviceCreationFailed(let status): return "Couldn't create the capture device (\(SystemAudioTap.explain(status)))."
        case .ioProcCreationFailed(let status): return "Couldn't attach to the capture device (\(SystemAudioTap.explain(status)))."
        case .deviceStartFailed(let status): return "Couldn't start system audio capture (\(SystemAudioTap.explain(status)))."
        }
    }
}

final class SystemAudioTap {
    struct Configuration {
        var deviceName = "Megaphone System Audio"
        /// Stable UID (+ one ".fallback") rather than a fresh UUID per start, so crashes can't
        /// accumulate HAL settings entries for throwaway devices.
        var aggregateUID = (Bundle.main.bundleIdentifier ?? "com.kuberwastaken.megaphone") + ".system-audio-tap"
        var excludeOwnProcess = true
        /// `.unmuted`: the user keeps hearing everything; we only listen.
        var muteBehavior: CATapMuteBehavior = .unmuted
        /// Buffers allowed to queue for a slow consumer before new ones are dropped.
        var maxPendingBuffers = 500
    }

    /// Called on the delivery queue with a private copy of each IO cycle's audio.
    var onBuffer: ((AVAudioPCMBuffer) -> Void)?

    var hasReceivedNonSilentAudio: Bool { withState { $0.sawSignal } }

    private struct State {
        var running = false
        var generation: UInt64 = 0
        var format: AVAudioFormat?
        var sawSignal = false
        var pending = 0
        var dropped = 0
    }

    private struct Listener {
        let objectID: AudioObjectID
        let address: AudioObjectPropertyAddress
        let block: AudioObjectPropertyListenerBlock
    }

    private static let ioQueueKey = DispatchSpecificKey<Bool>()

    private let config: Configuration
    private let deliveryQueue = DispatchQueue(label: "com.kuberwastaken.megaphone.system-audio.delivery", qos: .userInitiated)
    private let ioQueue = DispatchQueue(label: "com.kuberwastaken.megaphone.system-audio.io", qos: .userInteractive)
    private let listenerQueue = DispatchQueue(label: "com.kuberwastaken.megaphone.system-audio.listeners", qos: .utility)

    // HAL objects: guarded by controlLock (start/stop only). Never touched from the IO path.
    private let controlLock = NSLock()
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var listeners: [Listener] = []

    // Shared with the IO path: guarded by stateLock, never held across a HAL call.
    private let stateLock = NSLock()
    private var state = State()

    init(configuration: Configuration = Configuration()) {
        self.config = configuration
        ioQueue.setSpecific(key: Self.ioQueueKey, value: true)
    }

    deinit { stop() }

    // MARK: Public

    func start() throws {
        controlLock.lock()
        defer { controlLock.unlock() }
        guard ioProcID == nil, tapID == kAudioObjectUnknown else { throw SystemAudioTapError.alreadyRunning }
        do {
            try startLocked()
        } catch {
            teardownLocked()
            tapLog.error("System audio tap failed to start: \(String(describing: error), privacy: .public)")
            throw error
        }
    }

    func stop() {
        controlLock.lock()
        defer { controlLock.unlock() }
        teardownLocked()
    }

    // MARK: Build / teardown

    private func startLocked() throws {
        // 1. Process tap: global stereo mix of every process except Megaphone. macOS asks for
        //    "System Audio Recording" the first time such a tap starts recording.
        let tapDescription = CATapDescription(stereoGlobalTapButExcludeProcesses: excludedProcessObjects())
        tapDescription.uuid = UUID()
        tapDescription.name = config.deviceName
        tapDescription.isPrivate = true
        tapDescription.muteBehavior = config.muteBehavior

        var newTapID = AudioObjectID(kAudioObjectUnknown)
        var status = AudioHardwareCreateProcessTap(tapDescription, &newTapID)
        guard status == noErr, newTapID != kAudioObjectUnknown else {
            throw SystemAudioTapError.tapCreationFailed(status)
        }
        tapID = newTapID

        // 2. Private aggregate device whose only member is the tap: no rebuild on output-route
        //    changes, and no foreign input buffers in the IOProc.
        var newAggregateID = AudioObjectID(kAudioObjectUnknown)
        for uid in [config.aggregateUID, config.aggregateUID + ".fallback"] {
            let description = Self.aggregateDescription(name: config.deviceName, uid: uid, tapUUID: tapDescription.uuid)
            status = AudioHardwareCreateAggregateDevice(description as CFDictionary, &newAggregateID)
            if status == noErr, newAggregateID != kAudioObjectUnknown { break }
            tapLog.warning("Aggregate UID \(uid, privacy: .public) refused: \(Self.explain(status), privacy: .public)")
            newAggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        guard newAggregateID != kAudioObjectUnknown else {
            throw SystemAudioTapError.aggregateDeviceCreationFailed(status)
        }
        aggregateID = newAggregateID

        // 3. Format.
        let format = try Self.readFormat(tapID: newTapID, aggregateID: newAggregateID)
        let generation: UInt64 = withState { s in
            s.generation &+= 1
            s.format = format
            s.running = true
            s.sawSignal = false
            s.pending = 0
            s.dropped = 0
            return s.generation
        }

        // 4. IOProc. Runs on ioQueue, synchronously with the HAL's IO cycle: copy, don't block.
        var newProcID: AudioDeviceIOProcID?
        status = AudioDeviceCreateIOProcIDWithBlock(&newProcID, newAggregateID, ioQueue) { [weak self] _, inputData, _, _, _ in
            self?.handleInput(inputData, generation: generation)
        }
        guard status == noErr, let procID = newProcID else {
            throw SystemAudioTapError.ioProcCreationFailed(status)
        }
        ioProcID = procID

        // 5. Follow live format changes.
        addFormatListener(on: newAggregateID, selector: kAudioDevicePropertyNominalSampleRate, generation: generation)
        addFormatListener(on: newTapID, selector: kAudioTapPropertyFormat, generation: generation)

        // 6. Go. (Tap auto-start is off, so this returns immediately even if nothing plays.)
        status = AudioDeviceStart(newAggregateID, procID)
        guard status == noErr else { throw SystemAudioTapError.deviceStartFailed(status) }

        tapLog.info("System audio tap running: \(format.sampleRate) Hz, \(format.channelCount) ch")
    }

    /// Release order matters: stop → destroy IOProc → drain IO queue → destroy aggregate → destroy
    /// tap. AudioDeviceStop does not wait for blocks already dispatched to the IO queue.
    private func teardownLocked() {
        withState { s in
            s.running = false
            s.generation &+= 1
            s.format = nil
        }
        for listener in listeners {
            var address = listener.address
            AudioObjectRemovePropertyListenerBlock(listener.objectID, &address, listenerQueue, listener.block)
        }
        listeners.removeAll()

        if let procID = ioProcID {
            AudioDeviceStop(aggregateID, procID)
            AudioDeviceDestroyIOProcID(aggregateID, procID)
            ioProcID = nil
        }
        if DispatchQueue.getSpecific(key: Self.ioQueueKey) != true {
            ioQueue.sync {}
        }
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }

    // MARK: IO path

    private func handleInput(_ inputData: UnsafePointer<AudioBufferList>, generation: UInt64) {
        stateLock.lock()
        let live = state.running && state.generation == generation
        let currentFormat = state.format
        let checkForSignal = !state.sawSignal
        stateLock.unlock()
        guard live, let format = currentFormat else { return }

        guard let buffer = Self.copyTapStream(from: inputData, format: format) else {
            withState { $0.dropped += 1 }
            return
        }
        let hasSignal = checkForSignal && Self.containsSignal(buffer)

        stateLock.lock()
        if hasSignal { state.sawSignal = true }
        let accepted = state.pending < config.maxPendingBuffers
        if accepted { state.pending += 1 } else { state.dropped += 1 }
        stateLock.unlock()
        guard accepted else { return }

        deliveryQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let current = self.state.running && self.state.generation == generation
            if self.state.generation == generation { self.state.pending -= 1 }
            self.stateLock.unlock()
            if current { self.onBuffer?(buffer) }
        }
    }

    /// Copies the tap's stream out of the IOProc input list. The tap is always the LAST
    /// buffer(s): if the aggregate ever gains a sub-device with inputs, those come first.
    private static func copyTapStream(from inputData: UnsafePointer<AudioBufferList>, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let input = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputData))
        let streamBuffers = format.isInterleaved ? 1 : Int(format.channelCount)
        guard streamBuffers > 0, input.count >= streamBuffers else { return nil }
        let first = input.count - streamBuffers
        let channelsPerBuffer: UInt32 = format.isInterleaved ? format.channelCount : 1
        let bytesPerFrame = Int(format.streamDescription.pointee.mBytesPerFrame)
        guard bytesPerFrame > 0, input[first].mNumberChannels == channelsPerBuffer else { return nil }

        let frames = Int(input[first].mDataByteSize) / bytesPerFrame
        guard frames > 0,
              let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { return nil }
        copy.frameLength = AVAudioFrameCount(frames)

        let output = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        guard output.count == streamBuffers else { return nil }
        for index in 0..<streamBuffers {
            let source = input[first + index]
            guard let from = source.mData, let to = output[index].mData else { return nil }
            memcpy(to, from, min(Int(source.mDataByteSize), Int(output[index].mDataByteSize)))
        }
        return copy
    }

    private static func containsSignal(_ buffer: AVAudioPCMBuffer) -> Bool {
        for audioBuffer in UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList) {
            guard let data = audioBuffer.mData else { continue }
            let samples = data.assumingMemoryBound(to: Float.self)
            let count = Int(audioBuffer.mDataByteSize) / MemoryLayout<Float>.size
            for index in 0..<count where samples[index] != 0 { return true }
        }
        return false
    }

    // MARK: Format

    private func addFormatListener(on objectID: AudioObjectID, selector: AudioObjectPropertySelector, generation: UInt64) {
        var address = AudioObjectPropertyAddress(mSelector: selector,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        let tap = tapID
        let aggregate = aggregateID
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.refreshFormat(tapID: tap, aggregateID: aggregate, generation: generation)
        }
        if AudioObjectAddPropertyListenerBlock(objectID, &address, listenerQueue, block) == noErr {
            listeners.append(Listener(objectID: objectID, address: address, block: block))
        }
    }

    private func refreshFormat(tapID: AudioObjectID, aggregateID: AudioObjectID, generation: UInt64) {
        guard let newFormat = try? Self.readFormat(tapID: tapID, aggregateID: aggregateID) else { return }
        stateLock.lock()
        if state.running, state.generation == generation, state.format != newFormat {
            state.format = newFormat
            tapLog.notice("System audio format changed: \(newFormat.sampleRate) Hz, \(newFormat.channelCount) ch")
        }
        stateLock.unlock()
    }

    private static func readFormat(tapID: AudioObjectID, aggregateID: AudioObjectID) throws -> AVAudioFormat {
        var address = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &asbd)
        guard status == noErr else { throw SystemAudioTapError.tapFormatUnreadable(status) }

        if let nominal = float64Property(aggregateID, kAudioDevicePropertyNominalSampleRate),
           nominal > 0, abs(nominal - asbd.mSampleRate) >= 1 {
            asbd.mSampleRate = nominal
        }
        let isFloat32PCM = asbd.mFormatID == kAudioFormatLinearPCM
            && (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
            && asbd.mBitsPerChannel == 32
        guard isFloat32PCM, asbd.mSampleRate > 0, asbd.mChannelsPerFrame > 0,
              let format = AVAudioFormat(streamDescription: &asbd) else {
            throw SystemAudioTapError.unsupportedTapFormat
        }
        return format
    }

    // MARK: Helpers

    private func excludedProcessObjects() -> [AudioObjectID] {
        guard config.excludeOwnProcess,
              let own = Self.processObjectID(for: ProcessInfo.processInfo.processIdentifier) else { return [] }
        return [own]
    }

    private static func processObjectID(for pid: pid_t) -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var qualifier = pid
        var objectID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                                UInt32(MemoryLayout<pid_t>.size), &qualifier, &size, &objectID)
        return status == noErr && objectID != kAudioObjectUnknown ? objectID : nil
    }

    private static func aggregateDescription(name: String, uid: String, tapUUID: UUID) -> [String: Any] {
        // Tap list entries are dictionaries of UID strings, NOT CATapDescription objects.
        let tapEntry: [String: Any] = [
            kAudioSubTapUIDKey: tapUUID.uuidString,
            kAudioSubTapDriftCompensationKey: true,
        ]
        return [
            kAudioAggregateDeviceNameKey: name,
            kAudioAggregateDeviceUIDKey: uid,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            // true would make AudioDeviceStart wait for the first tapped audio (a Zoom hang).
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceTapListKey: [tapEntry],
        ]
    }

    private static func float64Property(_ objectID: AudioObjectID, _ selector: AudioObjectPropertySelector) -> Float64? {
        var address = AudioObjectPropertyAddress(mSelector: selector,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        return AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    private func withState<T>(_ body: (inout State) -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return body(&state)
    }

    static func explain(_ status: OSStatus) -> String {
        switch status {
        case kAudioHardwareIllegalOperationError: return "illegal operation"
        case kAudioHardwareBadObjectError: return "bad object"
        case kAudioHardwareUnsupportedOperationError: return "unsupported"
        case kAudioDevicePermissionsError: return "no permission — allow System Audio Recording in System Settings"
        case kAudioHardwareNotRunningError: return "coreaudiod is not running"
        default: return "error \(status)"
        }
    }
}
