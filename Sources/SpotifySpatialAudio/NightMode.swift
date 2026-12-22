//
//  NightMode.swift
//
//  Turns the position of the volume control into how quiet the music is for the ear.
//

import AudioToolbox
import SpatialCore

/// macOS does not know how loud anything is at the ear, so this rests on assumptions:
/// * Normal volume is three quarters of the volume control, and music is then heard at about
///   75 phon. From there up night mode changes nothing.
/// * The whole control covers 64 dB in even steps. The Mac's own speakers report that.
///   Bluetooth headphones report decibels that contradict themselves, so the position of the
///   control counts for every device.
/// * The volume inside the playing app is all the way up.
enum NightMode {
    static let normalVolume = 0.75
    static let controlRange = 64.0
    /// For outputs without a volume control, such as many displays and audio interfaces. Night
    /// mode was switched on for a reason, so they get the correction for about 56 % volume.
    static let quietIfUnknown = 12.0

    /// How many dB below normal the music plays. `volume` is 0...1, nil without a control.
    static func quiet(volume: Double?) -> Double {
        guard let volume, volume.isFinite else { return quietIfUnknown }
        return min(Double(SSA_NIGHT_MOST), max(0, controlRange * (normalVolume - volume)))
    }
}

extension OutputDevice {
    /// The position that the volume keys and the menu bar change, also for devices that only
    /// have one control for each channel.
    static let volumeProperty = kAudioHardwareServiceDeviceProperty_VirtualMainVolume

    /// 0...1, or nil if the device has no volume control.
    var volume: Double? {
        let value = HAL.value(id, Self.volumeProperty, kAudioObjectPropertyScopeOutput, or: Float32(-1))
        return value >= 0 ? Double(value) : nil
    }
}
