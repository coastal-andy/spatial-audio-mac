//
//  AudioApps.swift
//
//  Which apps use audio, and which of them should be played as spatial audio.
//

import AppKit
import CoreAudio
import Foundation

struct AudioApp: Identifiable, Equatable {
    /// Bundle identifier of the app, also when a helper process makes the sound.
    let id: String
    let name: String
    let path: String
    var isPlaying = false
    var treatment = Treatment.spatial
}

enum Treatment: Equatable {
    case spatial
    case leftAlone(Reason)

    enum Reason: Equatable {
        case choice, dolbyAtmos, call, production, microphone, otherOutput

        var text: String {
            switch self {
            case .choice: "Left alone"
            case .dolbyAtmos: "Plays real Dolby Atmos by itself"
            case .call: "Calls stay clear"
            case .production: "Left alone for music and video work"
            case .microphone: "Left alone while it uses the microphone"
            case .otherOutput: "Plays on another output"
            }
        }
    }

    var isSpatial: Bool { self == .spatial }

    /// These hand multichannel Atmos to macOS, which renders it for AirPods with head tracking.
    /// Capturing them would reduce it to stereo first.
    static let dolbyAtmosApps: Set = ["com.apple.Music", "com.apple.TV"]

    static let callApps: Set = [
        "com.apple.FaceTime", "com.apple.mobilephone", "us.zoom.xos", "com.microsoft.teams", "com.microsoft.teams2",
        "com.hnc.Discord", "com.tinyspeck.slackmacgap", "Cisco-Systems.Spark", "com.cisco.webexmeetingsapp",
        "com.skype.skype", "net.whatsapp.WhatsApp",
    ]

    static let productionApps: Set = [
        "com.apple.logic10", "com.apple.garageband10", "com.apple.FinalCut", "com.ableton.live",
    ]

    /// - Parameter choice: what the listener picked for this app, if anything.
    static func decide(bundleID: String, choice: Bool?, usesMicrophone: Bool, playsElsewhere: Bool) -> Treatment {
        // Capturing would move the sound to the default output, against the app's own setting.
        if playsElsewhere { return .leftAlone(.otherOutput) }
        if let choice { return choice ? .spatial : .leftAlone(.choice) }
        if dolbyAtmosApps.contains(bundleID) { return .leftAlone(.dolbyAtmos) }
        if callApps.contains(bundleID) { return .leftAlone(.call) }
        if productionApps.contains(bundleID) { return .leftAlone(.production) }
        // Covers calls in any other app, such as a meeting in a browser tab.
        if usesMicrophone { return .leftAlone(.microphone) }
        return .spatial
    }
}

/// Finds the app behind an audio process.
final class AppResolver {
    struct Owner: Equatable {
        let id: String, name: String, path: String
    }

    private var cache: [AudioObjectID: (pid: pid_t, owner: Owner?)] = [:]

    func owner(of process: AudioObjectID) -> Owner? {
        let pid = HAL.value(process, kAudioProcessPropertyPID, or: pid_t(-1))
        guard pid > 0, pid != getpid() else { return nil }
        if let known = cache[process], known.pid == pid { return known.owner }
        let owner = Self.owner(pid: pid)
        cache[process] = (pid, owner)
        return owner
    }

    func forget(allBut processes: [AudioObjectID]) {
        let keep = Set(processes)
        cache = cache.filter { keep.contains($0.key) }
    }

    static func owner(pid: pid_t) -> Owner? {
        // Safari's sound comes from a WebKit service outside any app, so ask who started it.
        let app = path(of: pid).flatMap(outermostApp) ?? responsible?(pid).flatMapPath().flatMap(outermostApp)
        return app.flatMap(describe)
    }

    static func describe(appAt path: String) -> Owner? {
        guard let id = Bundle(path: path)?.bundleIdentifier else { return nil }
        let name = FileManager.default.displayName(atPath: path)
        return Owner(id: id, name: name.hasSuffix(".app") ? String(name.dropLast(4)) : name, path: path)
    }

    /// "/Applications/A.app/Contents/Frameworks/A Helper.app/..." -> "/Applications/A.app".
    /// System agents are not apps a listener would recognise, so they give nil.
    static func outermostApp(in path: String) -> String? {
        guard !path.hasPrefix("/System/Library/"), let end = path.range(of: ".app/") else { return nil }
        return path[..<end.lowerBound] + ".app"
    }

    fileprivate static func path(of pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        return proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : nil
    }

    /// Not in the public headers. Without it only Safari and other WebKit apps are missed.
    private static let responsible: ((pid_t) -> pid_t)? = {
        typealias Function = @convention(c) (pid_t) -> pid_t
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") else { return nil }
        return unsafeBitCast(symbol, to: Function.self)
    }()
}

private extension pid_t {
    func flatMapPath() -> String? { self > 0 ? AppResolver.path(of: self) : nil }
}

/// Takes stock of all audio processes.
final class AudioAppScanner {
    struct Result: Equatable {
        var apps: [AudioApp] = []
        /// Processes to capture.
        var captured: [AudioObjectID] = []
    }

    private let resolver = AppResolver()
    /// Many background agents register for audio without making a sound. Only list real players.
    private var hasPlayed: Set<String> = []
    private var installed: [String: AppResolver.Owner?] = [:]

    func scan(output: AudioObjectID?, choices: [String: Bool]) -> Result {
        let processes = HAL.ids(HAL.system, kAudioHardwarePropertyProcessObjectList)
        resolver.forget(allBut: processes)

        var groups: [String: (owner: AppResolver.Owner, processes: [AudioObjectID])] = [:]
        for process in processes {
            guard let owner = resolver.owner(of: process) else { continue }
            groups[owner.id, default: (owner, [])].processes.append(process)
        }

        var result = Result()
        for (id, group) in groups {
            let devices = group.processes.flatMap { HAL.ids($0, kAudioProcessPropertyDevices, kAudioObjectPropertyScopeOutput) }
            let treatment = Treatment.decide(
                bundleID: id, choice: choices[id],
                usesMicrophone: group.processes.contains { HAL.value($0, kAudioProcessPropertyIsRunningInput, or: UInt32(0)) != 0 },
                playsElsewhere: output.map { !devices.isEmpty && !devices.contains($0) } ?? false)
            let isPlaying = group.processes.contains(where: HAL.isPlaying)
            if isPlaying { hasPlayed.insert(id) }
            if treatment.isSpatial { result.captured += group.processes }
            if hasPlayed.contains(id) || choices[id] != nil || Treatment.dolbyAtmosApps.contains(id) {
                result.apps.append(AudioApp(id: id, name: group.owner.name, path: group.owner.path, isPlaying: isPlaying, treatment: treatment))
            }
        }

        // Also show apps with a rule of their own that are not running.
        let missing = Set(choices.keys).union(Treatment.dolbyAtmosApps).subtracting(groups.keys)
        for id in missing {
            if installed[id] == nil {
                let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
                installed[id] = .some(url.flatMap { AppResolver.describe(appAt: $0.path) })
            }
            guard let owner = installed[id] ?? nil else { continue }
            result.apps.append(AudioApp(id: id, name: owner.name, path: owner.path,
                                        treatment: .decide(bundleID: id, choice: choices[id], usesMicrophone: false, playsElsewhere: false)))
        }
        result.apps.sort { ($0.isPlaying ? 0 : 1, $0.name.lowercased()) < ($1.isPlaying ? 0 : 1, $1.name.lowercased()) }
        result.captured.sort()
        return result
    }
}

/// macOS delivers silence instead of an error when audio capture is not allowed.
enum CapturePermission {
    case granted, denied, unknown

    /// Uses the check behind the permission question itself. It is not in the public headers,
    /// so `unknown` must always be handled.
    static var current: CapturePermission {
        switch preflight?("kTCCServiceAudioCapture" as CFString, nil) {
        case 0: .granted
        case 1: .denied
        default: .unknown
        }
    }

    private static let preflight: ((CFString, CFDictionary?) -> Int)? = {
        typealias Function = @convention(c) (CFString, CFDictionary?) -> Int
        guard let library = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW),
              let symbol = dlsym(library, "TCCAccessPreflight") else { return nil }
        return unsafeBitCast(symbol, to: Function.self)
    }()
}
