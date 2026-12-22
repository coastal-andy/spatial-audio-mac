//
//  App.swift
//

import ServiceManagement
import SpatialCore
import SwiftUI

@main
struct SpotifySpatialAudioApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    var body: some Scene {
        MenuBarExtra {
            ContentView(model: delegate.model)
        } label: {
            MenuBarIcon(model: delegate.model)
        }
        .menuBarExtraStyle(.window)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()

    func applicationDidFinishLaunching(_ notification: Notification) { model.start() }
    func applicationWillTerminate(_ notification: Notification) {
        model.saveNow()
        model.pipeline.shutDown()
    }
}

private struct MenuBarIcon: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Image(systemName: symbol).accessibilityLabel("Spatial Audio")
    }

    private var symbol: String {
        switch model.snapshot.status {
        case .active: "waveform.circle.fill"
        case .needsPermission, .failed: "exclamationmark.circle"
        case .off: "waveform.slash"
        case .ready: "waveform"
        }
    }
}

/// Changes about 30 times a second, so only the speaker map may observe it.
final class MeterModel: ObservableObject {
    @Published fileprivate(set) var levels = [Float](repeating: 0, count: Int(SSA_BED_CHANNELS))
    @Published fileprivate(set) var pose = HeadPose()
}

final class AppModel: ObservableObject {
    @Published private(set) var snapshot = Snapshot()
    @Published private(set) var loginItemError: String?
    @Published var settings: Settings {
        didSet {
            guard settings != oldValue else { return }
            pipeline.apply(settings)
            saveSoon()
        }
    }

    let meters = MeterModel()
    let pipeline = Pipeline()
    private let defaults: UserDefaults?
    private var pendingSave: DispatchWorkItem?

    init(defaults: UserDefaults? = .standard) {
        self.defaults = defaults
        settings = defaults.map { Settings.load(from: $0) } ?? Settings()
        pipeline.onChange = { [weak self] in self?.snapshot = $0 }
    }

    /// A fixed state for tests and screenshots. Saves nothing.
    convenience init(showing snapshot: Snapshot, levels: [Float], pose: HeadPose) {
        self.init(defaults: nil)
        self.snapshot = snapshot
        meters.levels = levels
        meters.pose = pose
    }

    /// For tests.
    func show(volume: Double?) { snapshot.volume = volume }

    func start() { pipeline.start(settings) }

    /// A slider sends many values a second. Only the last one is worth writing down.
    private func saveSoon() {
        pendingSave?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.saveNow() }
        pendingSave = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: item)
    }

    func saveNow() {
        pendingSave?.cancel()
        if let defaults { settings.save(to: defaults) }
    }

    /// Called about 30 times a second while the panel is open.
    func refreshMeters() {
        pipeline.readMeters { [meters] reading, pose in
            let peaks: [Float] = reading.map { m in withUnsafeBytes(of: m.bed) { Array($0.bindMemory(to: Float.self)) } }
                ?? [Float](repeating: 0, count: meters.levels.count)
            // -48 dB...0 dB -> 0...1, with a slow fall.
            let levels = zip(meters.levels, peaks).map { old, peak -> Float in
                let level = max(old * 0.86, min(1, max(0, 1 + 20 * log10(max(peak, 1e-6)) / 48)))
                return level < 0.01 ? 0 : level
            }
            if levels != meters.levels { meters.levels = levels }
            if pose != meters.pose { meters.pose = pose }
        }
    }

    var opensAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                loginItemError = nil
            } catch { loginItemError = error.localizedDescription }
            objectWillChange.send()
        }
    }

    func openPrivacySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture")!)
    }

    func openMusic() {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Music") else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    func setSpatial(_ on: Bool, for app: AudioApp) {
        let standard = Treatment.decide(bundleID: app.id, choice: nil, usesMicrophone: false, playsElsewhere: false).isSpatial
        // Going back to the standard rule removes the choice. An app that is only paused for its
        // microphone needs an explicit yes.
        settings.apps[app.id] = on == standard && app.treatment != .leftAlone(.microphone) ? nil : on
    }
}
