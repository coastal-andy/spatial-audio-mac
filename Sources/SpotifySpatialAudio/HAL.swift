//
//  HAL.swift
//
//  Small typed wrappers around Core Audio object properties.
//

import CoreAudio
import Foundation

struct HALError: LocalizedError {
    let action: String
    let code: OSStatus

    var errorDescription: String? {
        let bytes = withUnsafeBytes(of: code.bigEndian, Array.init)
        let text = bytes.allSatisfy { (32..<127).contains($0) }
            ? "'" + String(decoding: bytes, as: UTF8.self) + "'" : String(code)
        return "\(action) failed (\(text))"
    }
}

func check(_ code: OSStatus, _ action: String) throws {
    if code != noErr { throw HALError(action: action, code: code) }
}

enum HAL {
    static let system = AudioObjectID(kAudioObjectSystemObject)

    static func address(_ selector: AudioObjectPropertySelector,
                        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    /// For plain values only (numbers, IDs, C structs).
    static func value<T>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
                         _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, or fallback: T) -> T {
        var address = address(selector, scope)
        var value = fallback
        var size = UInt32(MemoryLayout<T>.size)
        let code = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(id, &address, 0, nil, &size, $0) }
        return code == noErr ? value : fallback
    }

    static func ids(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
                    _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
        var address = address(selector, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var list = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &list) == noErr else { return [] }
        return Array(list.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let code = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(id, &address, 0, nil, &size, $0) }
        guard code == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }

    static func isPlaying(_ process: AudioObjectID) -> Bool {
        value(process, kAudioProcessPropertyIsRunningOutput, or: UInt32(0)) != 0
    }
}

/// Keeps a property listener registered for as long as it is alive.
final class HALListener {
    private let id: AudioObjectID
    private var address: AudioObjectPropertyAddress
    private let queue: DispatchQueue
    private let block: AudioObjectPropertyListenerBlock

    init(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
         on queue: DispatchQueue, _ action: @escaping () -> Void) {
        self.id = id
        self.queue = queue
        address = HAL.address(selector, scope)
        block = { _, _ in action() }
        AudioObjectAddPropertyListenerBlock(id, &address, queue, block)
    }

    deinit { AudioObjectRemovePropertyListenerBlock(id, &address, queue, block) }
}

struct OutputDevice: Equatable {
    enum Kind: String { case headphones, builtInSpeakers, externalSpeakers }

    let id: AudioObjectID
    /// The device chosen in macOS. Differs from `id` when that one combines several devices.
    let selected: AudioObjectID
    let uid: String
    let name: String
    let sampleRate: Double
    let kind: Kind
    /// Zero-based device channels for left and right.
    let left: UInt32
    let right: UInt32

    static func current() -> OutputDevice? {
        var id = HAL.value(HAL.system, kAudioHardwarePropertyDefaultOutputDevice, or: AudioObjectID(kAudioObjectUnknown))
        guard id != kAudioObjectUnknown else { return nil }
        let selected = id
        var transport = HAL.value(id, kAudioDevicePropertyTransportType, or: UInt32(0))
        if transport == kAudioDeviceTransportTypeAggregate,
           let main = HAL.string(id, kAudioAggregateDevicePropertyMainSubDevice),
           let sub = HAL.ids(id, kAudioAggregateDevicePropertyActiveSubDeviceList).first(where: { HAL.string($0, kAudioDevicePropertyDeviceUID) == main }) {
            // Aggregates cannot be nested, so play through the device that leads this one.
            id = sub
            transport = HAL.value(id, kAudioDevicePropertyTransportType, or: UInt32(0))
        }
        guard let uid = HAL.string(id, kAudioDevicePropertyDeviceUID) else { return nil }
        let stereo = HAL.value(id, kAudioDevicePropertyPreferredChannelsForStereo, kAudioObjectPropertyScopeOutput, or: (UInt32(1), UInt32(2)))
        return OutputDevice(
            id: id, selected: selected, uid: uid,
            name: HAL.string(id, kAudioObjectPropertyName) ?? "Unknown output",
            sampleRate: HAL.value(id, kAudioDevicePropertyNominalSampleRate, or: 48000.0),
            kind: kind(transport: transport, uid: uid),
            left: max(stereo.0, 1) - 1, right: max(stereo.1, 1) - 1)
    }

    static func kind(transport: UInt32, uid: String) -> Kind {
        switch transport {
        case kAudioDeviceTransportTypeBuiltIn:
            // The headphone jack is a separate built-in device.
            return uid.localizedCaseInsensitiveContains("headphone") ? .headphones : .builtInSpeakers
        case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort,
             kAudioDeviceTransportTypeAirPlay, kAudioDeviceTransportTypeThunderbolt:
            return .externalSpeakers
        default:
            return .headphones
        }
    }
}
