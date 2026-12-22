//
//  Settings.swift
//

import Foundation
import SpatialCore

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
    var isOn = true
    /// 0...1.5, how much ambience comes from behind the listener. 1 is what macOS uses.
    var immersion = 1.0
    /// 0...1, up to 6 dB more low end.
    var warmth = 0.0
    /// Makes up for what the ear loses at low volume.
    var nightMode = false
    var headTracking = true
    var output = OutputMode.automatic
    /// Apps the listener decided about: true for spatial, false for left alone.
    var apps: [String: Bool] = [:]

    init() {}

    /// Values missing from an older version keep their defaults.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        isOn = try c.decodeIfPresent(Bool.self, forKey: .isOn) ?? isOn
        immersion = try c.decodeIfPresent(Double.self, forKey: .immersion) ?? immersion
        warmth = try c.decodeIfPresent(Double.self, forKey: .warmth) ?? warmth
        nightMode = try c.decodeIfPresent(Bool.self, forKey: .nightMode) ?? nightMode
        headTracking = try c.decodeIfPresent(Bool.self, forKey: .headTracking) ?? headTracking
        output = try c.decodeIfPresent(OutputMode.self, forKey: .output) ?? output
        apps = try c.decodeIfPresent([String: Bool].self, forKey: .apps) ?? apps
    }

    var params: ssa_params { ssa_params(surround: Float(immersion), warmth: 6 * Float(warmth)) }

    /// How many dB below normal volume night mode has to make up for. 0 while it is off.
    func quiet(at volume: Double?) -> Float { nightMode ? Float(NightMode.quiet(volume: volume)) : 0 }

    private static let key = "settings"

    static func load(from defaults: UserDefaults = .standard) -> Settings {
        guard let data = defaults.data(forKey: key), let s = try? JSONDecoder().decode(Settings.self, from: data) else { return Settings() }
        return s
    }

    func save(to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.key) }
    }
}
