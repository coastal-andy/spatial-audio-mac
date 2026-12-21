//
//  CaptureSession.swift
//
//  One tap on the captured apps + one private aggregate device + one render engine, bound
//  to one output device. A changed device or sample rate needs a new session.
//

import CoreAudio
import Foundation
import SpatialCore

final class CaptureSession {
    private(set) var processes: [AudioObjectID]
    let output: OutputDevice
    let engine: OpaquePointer
    private(set) var isRunning = false
    /// False while the apps are still heard directly and the engine only listens.
    private(set) var hasTakenOver = false

    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var device = AudioObjectID(kAudioObjectUnknown)
    private var proc: AudioDeviceIOProcID?
    private let description: CATapDescription

    /// - Parameter trusted: capture is known to work, so the apps' direct output can be
    ///   replaced from the first sample. Otherwise call `takeOver()` once sound arrives.
    init(processes: [AudioObjectID], output: OutputDevice, kind: OutputDevice.Kind, trusted: Bool) throws {
        self.processes = processes
        self.output = output

        description = CATapDescription(stereoMixdownOfProcesses: processes)
        description.name = "Spatial Audio"
        description.isPrivate = true
        // Muting lasts only while this app reads the tap. If the app quits or crashes,
        // the other apps are audible again by themselves.
        description.muteBehavior = trusted ? .mutedWhenTapped : .unmuted
        try check(AudioHardwareCreateProcessTap(description, &tap), "Capturing audio")

        var rate = output.sampleRate
        do {
            let composition: [String: Any] = [
                kAudioAggregateDeviceNameKey: "Spatial Audio",
                kAudioAggregateDeviceUIDKey: "SpatialAudio." + UUID().uuidString,
                kAudioAggregateDeviceMainSubDeviceKey: output.uid,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceIsStackedKey: false,
                kAudioAggregateDeviceTapAutoStartKey: false,
                kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: output.uid]],
                kAudioAggregateDeviceTapListKey: [[
                    kAudioSubTapUIDKey: description.uuid.uuidString,
                    kAudioSubTapDriftCompensationKey: true,
                    kAudioSubTapDriftCompensationQualityKey: kAudioAggregateDriftCompensationMaxQuality,
                ]],
            ]
            try check(AudioHardwareCreateAggregateDevice(composition as CFDictionary, &device), "Creating the audio device")

            // The HAL assembles the device asynchronously.
            let deadline = Date().addingTimeInterval(2)
            while HAL.ids(device, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput).isEmpty
                || HAL.ids(device, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput).isEmpty {
                if Date() > deadline { throw HALError(action: "Preparing \(output.name)", code: kAudioHardwareNotReadyError) }
                usleep(20_000)
            }
            rate = HAL.value(device, kAudioDevicePropertyNominalSampleRate, or: rate)
        } catch {
            if device != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(device) }
            AudioHardwareDestroyProcessTap(tap)
            throw error
        }

        let type: ssa_output_type = switch kind {
        case .headphones: SSA_OUTPUT_HEADPHONES
        case .builtInSpeakers: SSA_OUTPUT_BUILTIN_SPEAKERS
        case .externalSpeakers: SSA_OUTPUT_EXTERNAL_SPEAKERS
        }
        var code: OSStatus = noErr
        guard let engine = ssa_engine_create(rate, type, &code) else {
            AudioHardwareDestroyAggregateDevice(device)
            AudioHardwareDestroyProcessTap(tap)
            throw HALError(action: "Starting the spatial renderer", code: code)
        }
        self.engine = engine
        ssa_engine_set_output_channels(engine, output.left, output.right)
        ssa_engine_set_muted(engine, !trusted)
        hasTakenOver = trusted
    }

    deinit {
        close()
        ssa_engine_destroy(engine)
    }

    /// Releases the output device and gives the apps their own playback back, right now.
    func close() {
        stop()
        if device != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(device) }
        if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap) }
        device = AudioObjectID(kAudioObjectUnknown)
        tap = AudioObjectID(kAudioObjectUnknown)
    }

    func start() throws {
        guard !isRunning else { return }
        try check(AudioDeviceCreateIOProcID(device, ssa_engine_ioproc, UnsafeMutableRawPointer(engine), &proc), "Connecting to \(output.name)")
        useOnlyTheTapAsInput()
        let code = AudioDeviceStart(device, proc)
        if code != noErr, let proc {
            AudioDeviceDestroyIOProcID(device, proc)
            self.proc = nil
        }
        try check(code, "Playing on \(output.name)")
        isRunning = true
    }

    func stop() {
        guard isRunning, let proc else { return }
        AudioDeviceStop(device, proc)
        AudioDeviceDestroyIOProcID(device, proc)
        self.proc = nil
        isRunning = false
    }

    /// Silences the apps' direct output and starts playing the spatial version.
    func takeOver() throws {
        guard !hasTakenOver else { return }
        description.muteBehavior = .mutedWhenTapped
        try updateTap("Taking over playback")
        ssa_engine_set_muted(engine, false)
        hasTakenOver = true
    }

    /// Captures these processes from now on, without interrupting the others.
    func capture(_ processes: [AudioObjectID]) throws {
        guard processes != self.processes else { return }
        description.processes = processes
        try updateTap("Changing the captured apps")
        self.processes = processes
    }

    private func updateTap(_ action: String) throws {
        var address = HAL.address(kAudioTapPropertyDescription)
        var reference = Unmanaged.passUnretained(description)
        try check(AudioObjectSetPropertyData(tap, &address, 0, nil, UInt32(MemoryLayout.size(ofValue: reference)), &reference), action)
    }

    /// Headsets expose their microphone as an input of the same device. Switching those
    /// streams off keeps the microphone closed. The tap is always the last stream.
    private func useOnlyTheTapAsInput() {
        let count = HAL.ids(device, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput).count
        guard count > 1, let proc else { return }
        let flags = MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mStreamIsOn)!
        let size = flags + count * MemoryLayout<UInt32>.size
        let raw = UnsafeMutableRawPointer.allocate(byteCount: max(size, MemoryLayout<AudioHardwareIOProcStreamUsage>.size), alignment: 8)
        defer { raw.deallocate() }
        let usage = raw.bindMemory(to: AudioHardwareIOProcStreamUsage.self, capacity: 1)
        usage.pointee.mIOProc = unsafeBitCast(proc, to: UnsafeMutableRawPointer.self)
        usage.pointee.mNumberStreams = UInt32(count)
        for i in 0..<count { (raw + flags).storeBytes(of: i == count - 1 ? 1 : 0, toByteOffset: i * 4, as: UInt32.self) }
        var address = HAL.address(kAudioDevicePropertyIOProcStreamUsage, kAudioObjectPropertyScopeInput)
        AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(size), raw)
    }
}
