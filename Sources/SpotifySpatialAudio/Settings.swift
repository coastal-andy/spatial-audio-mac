//
//  Settings.swift
//

import Foundation
import SpatialCore

enum Preset: String, Codable, CaseIterable, Identifiable {
    case direct, wide, immersive, cinema, live

    var id: Self { self }
    var name: String { rawValue.capitalized }

    var summary: String {
        switch self {
        case .direct: "Apple's own spatial tuning, with almost no delay"
        case .wide: "The way macOS spatializes stereo, open to the sides"
        case .immersive: "Voice in front, instruments and ambience all around"
        case .cinema: "Wide, enveloping and with more low end"
        case .live: "A large hall with a long, airy tail"
        }
    }

    var mode: ssa_mode {
        switch self {
        case .direct: SSA_MODE_DIRECT
        case .wide: SSA_MODE_WIDE
        case .immersive, .cinema, .live: SSA_MODE_BED
        }
    }

    fileprivate var params: ssa_params {
        switch self {
        case .direct: // the upmixer rests, so only the warmth matters
            ssa_params(center: 0, wide: 0, surround: 0, height: 0, reflect: 0, lfe: 0, room: 0, decay: 0.4, warmth: 0)
        case .wide: // only surround and warmth matter
            ssa_params(center: 0, wide: 0, surround: 1, height: 0, reflect: 0, lfe: 0, room: 0, decay: 0.4, warmth: 0)
        case .immersive:
            ssa_params(center: 0.45, wide: 0.40, surround: 1.0, height: 0.90, reflect: 0.18, lfe: 0.25, room: 0.16, decay: 0.40, warmth: 0)
        case .cinema:
            ssa_params(center: 0.60, wide: 0.50, surround: 1.3, height: 1.00, reflect: 0.25, lfe: 0.70, room: 0.25, decay: 0.60, warmth: 2)
        case .live:
            ssa_params(center: 0.30, wide: 0.30, surround: 1.4, height: 1.20, reflect: 0.30, lfe: 0.30, room: 0.45, decay: 1.30, warmth: 0)
        }
    }
}

enum OutputMode: String, Codable, CaseIterable, Identifiable {
    case automatic, headphones, speakers

    var id: Self { self }
    var name: String { rawValue.capitalized }

    func kind(for detected: OutputDevice.Kind) -> OutputDevice.Kind {
        switch self {
        case .automatic: detected
        case .headphones: .headphones
        case .speakers: detected == .headphones ? .externalSpeakers : detected
        }
    }
}

struct Settings: Codable, Equatable {
    /// 2: direct became the standard preset, also for settings saved before it existed.
    private var version = 2
    var isOn = true
    var preset = Preset.direct
    /// 0...1.5, scales everything that is not the front stage.
    var immersion = 1.0
    /// 0...2, scales the ceiling speakers only.
    var height = 1.0
    /// 0...1, up to 6 dB more low end. At 0 the tone is that of the original.
    var warmth = 0.0
    var headTracking = true
    var output = OutputMode.automatic
    /// Apps the listener decided about: true for spatial, false for left alone.
    var apps: [String: Bool] = [:]

    init() {}

    /// Values missing from an older version keep their defaults.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        isOn = try c.decodeIfPresent(Bool.self, forKey: .isOn) ?? isOn
        if try c.decodeIfPresent(Int.self, forKey: .version) ?? 1 >= 2 {
            // A preset that no longer exists must not cost the other settings.
            preset = (try c.decodeIfPresent(String.self, forKey: .preset)).flatMap(Preset.init) ?? preset
        }
        immersion = try c.decodeIfPresent(Double.self, forKey: .immersion) ?? immersion
        height = try c.decodeIfPresent(Double.self, forKey: .height) ?? height
        warmth = try c.decodeIfPresent(Double.self, forKey: .warmth) ?? warmth
        headTracking = try c.decodeIfPresent(Bool.self, forKey: .headTracking) ?? headTracking
        output = try c.decodeIfPresent(OutputMode.self, forKey: .output) ?? output
        apps = try c.decodeIfPresent([String: Bool].self, forKey: .apps) ?? apps
    }

    var params: ssa_params {
        var p = preset.params
        let amount = Float(immersion)
        p.wide = min(0.9, p.wide * amount)
        p.surround *= amount
        p.height = min(3, p.height * amount * Float(height))
        p.reflect *= amount
        p.room *= amount
        p.warmth += 6 * Float(warmth)
        return p
    }

    private static let key = "settings"

    static func load(from defaults: UserDefaults = .standard) -> Settings {
        guard let data = defaults.data(forKey: key), let s = try? JSONDecoder().decode(Settings.self, from: data) else { return Settings() }
        return s
    }

    func save(to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.key) }
    }
}
