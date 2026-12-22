//
//  ContentView.swift
//

import SpatialCore
import SwiftUI

struct ContentView: View {
    @ObservedObject var model: AppModel
    @State private var comparing = false
    @State var showingApps = false

    private var snapshot: Snapshot { model.snapshot }

    var body: some View {
        // The main page keeps defining the size, so the panel does not jump between pages.
        main
            .opacity(showingApps ? 0 : 1)
            .allowsHitTesting(!showingApps)
            .accessibilityHidden(showingApps)
            .overlay {
                if showingApps { AppsPage(model: model) { showingApps = false } }
            }
            .frame(width: 320, alignment: .leading)
            .padding(16)
            .task {
                while !Task.isCancelled {
                    model.refreshMeters()
                    try? await Task.sleep(for: .milliseconds(33))
                }
            }
            .onDisappear {
                setComparing(false)
                showingApps = false
            }
    }

    private var main: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            notice
            SpeakerMap(meters: model.meters, dimmed: snapshot.status != .active || comparing)
                .frame(height: 188)
            compareButton
            Divider()
            sound
            Divider()
            apps
            Divider()
            output
            Divider()
            footer
        }
    }

    // MARK: Header

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Spatial Audio").font(.headline)
                Text(statusText).font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer()
            Toggle("Spatial audio", isOn: $model.settings.isOn)
                .toggleStyle(.switch)
                .labelsHidden()
        }
    }

    private var statusText: String {
        switch snapshot.status {
        case .off: "Off"
        case .ready: "Ready. Play something in any app"
        case .active: comparing ? "Playing the original" : model.settings.preset.mode == SSA_MODE_BED ? "Playing in 7.1.4" : "Playing as spatial audio"
        case .needsPermission: "Permission needed"
        case .failed: "Not working, trying again"
        }
    }

    @ViewBuilder private var notice: some View {
        switch snapshot.status {
        case .needsPermission:
            Notice(text: "macOS does not let this app hear other apps yet. Allow Spatial Audio under System Audio Recording Only. Everything plays normally until then.",
                   button: "Open Privacy Settings", action: model.openPrivacySettings)
        case .failed(let reason):
            Notice(text: reason)
        default:
            EmptyView()
        }
    }

    // MARK: Sound

    private var compareButton: some View {
        Text(comparing ? "Original stereo" : "Hold to hear the original")
            .font(.subheadline.weight(.medium))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 7)
            .background(.quaternary.opacity(comparing ? 1 : 0.5), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { _ in setComparing(true) }.onEnded { _ in setComparing(false) })
            .opacity(snapshot.status == .active ? 1 : 0.4)
            .allowsHitTesting(snapshot.status == .active)
            .accessibilityElement()
            .accessibilityLabel("Compare with the original stereo")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { setComparing(!comparing) }
    }

    private func setComparing(_ on: Bool) {
        guard comparing != on else { return }
        comparing = on
        model.pipeline.setBypass(on)
    }

    private var sound: some View {
        VStack(alignment: .leading, spacing: 10) {
            PresetPicker(selection: $model.settings.preset)
            Text(model.settings.preset.summary)
                .font(.caption)
                .foregroundStyle(.secondary)
            LabeledSlider(name: "Immersion", value: $model.settings.immersion, range: 0...1.5)
                .disabled(model.settings.preset == .direct)
            LabeledSlider(name: "Height", value: $model.settings.height, range: 0...2)
                .disabled(model.settings.preset.mode != SSA_MODE_BED)
            LabeledSlider(name: "Warmth", value: $model.settings.warmth, range: 0...1)
        }
    }

    // MARK: Apps

    private var apps: some View {
        Button { showingApps = true } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Apps")
                    Text(appsDetail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.callout.weight(.semibold)).foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var appsDetail: String {
        let playing = snapshot.apps.filter(\.isPlaying).map(\.name)
        return playing.isEmpty ? "No app is using audio" : "In use: " + playing.joined(separator: ", ")
    }

    // MARK: Output

    private var output: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(snapshot.outputName.isEmpty ? "Output" : snapshot.outputName).lineLimit(1)
                    Text(outputDetail).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Picker("Render for", selection: $model.settings.output) {
                    ForEach(OutputMode.allCases) { Text($0.name).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
            }
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Head tracking")
                    Text(headDetail).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if snapshot.headTracked {
                    Button("Recenter") { model.pipeline.recenter() }.controlSize(.small)
                }
                Toggle("Head tracking", isOn: $model.settings.headTracking)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .labelsHidden()
            }
        }
    }

    private var outputDetail: String {
        switch snapshot.outputKind {
        case .headphones: snapshot.personalized ? "Binaural, your personal profile" : "Binaural"
        case .builtInSpeakers: "Tuned for the Mac's speakers"
        case .externalSpeakers: "Stereo speakers"
        }
    }

    private var headDetail: String {
        if !model.settings.headTracking { return "Off" }
        if snapshot.headTrackingDenied { return "Allow it under Privacy, Motion & Fitness" }
        if snapshot.headTracked { return "Following your head" }
        return snapshot.outputKind == .headphones ? "Needs AirPods or Beats in your ears" : "Only with headphones"
    }

    // MARK: Footer

    private var footer: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Toggle("Open at login", isOn: Binding(get: { model.opensAtLogin }, set: { model.opensAtLogin = $0 }))
                Spacer()
                Button("Quit") { NSApplication.shared.terminate(nil) }.keyboardShortcut("q")
            }
            if let error = model.loginItemError {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
    }
}

private struct AppsPage: View {
    @ObservedObject var model: AppModel
    let close: () -> Void

    private var musicIsLeftAlone: Bool {
        model.snapshot.apps.contains { $0.id == "com.apple.Music" && !$0.treatment.isSpatial }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button(action: close) {
                Label("Apps", systemImage: "chevron.left").font(.headline).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Back")
            Text("Every app plays as spatial audio unless it is switched off here. Apps appear once they play something.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            ScrollView {
                VStack(spacing: 12) {
                    ForEach(model.snapshot.apps) { AppRow(app: $0, model: model) }
                }
            }
            .scrollIndicators(.automatic)
            if musicIsLeftAlone {
                Notice(text: "For real Dolby Atmos songs, use Apple Music and turn on Dolby Atmos in its Playback settings. It goes straight to your AirPods, untouched.",
                       button: "Open Music", action: model.openMusic)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

private struct AppRow: View {
    let app: AudioApp
    @ObservedObject var model: AppModel

    var body: some View {
        HStack(spacing: 10) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: app.path))
                .resizable()
                .frame(width: 26, height: 26)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(app.name).lineLimit(1)
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Toggle(app.name, isOn: Binding(get: { app.treatment.isSpatial }, set: { model.setSpatial($0, for: app) }))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .labelsHidden()
                .disabled(app.treatment == .leftAlone(.otherOutput))
        }
    }

    private var detail: String {
        switch app.treatment {
        case .leftAlone(let reason): reason.text
        case .spatial: app.isPlaying ? "Spatial, in use" : "Spatial"
        }
    }
}

private struct Notice: View {
    let text: String
    var button: String?
    var action: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
            if let button { Button(button, action: action) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// The system's segmented picker asks for more width each time the panel updates, which pushes
/// everything else sideways. These segments always share the width they are given.
private struct PresetPicker: View {
    @Binding var selection: Preset

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Preset.allCases) { preset in
                let isSelected = preset == selection
                Button { selection = preset } label: {
                    Text(preset.name)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                        .foregroundStyle(isSelected ? Color.white : Color.primary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                        .background(isSelected ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: 6))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(2)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Preset")
    }
}

private struct LabeledSlider: View {
    let name: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        HStack {
            Text(name).frame(width: 76, alignment: .leading)
            Slider(value: $value, in: range) { Text(name) }.labelsHidden()
            Text("\(Int((value * 100).rounded())) %")
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 48, alignment: .trailing)
        }
        .opacity(isEnabled ? 1 : 0.4)
    }
}

/// The virtual room from above: seven speakers around the listener, four on the ceiling.
private struct SpeakerMap: View {
    @ObservedObject var meters: MeterModel
    let dimmed: Bool

    /// Channel, degrees clockwise from the front, share of the full radius.
    private static let speakers: [(channel: Int, angle: Double, distance: Double)] = [
        (SSA_L, -30, 1), (SSA_R, 30, 1), (SSA_C, 0, 1), (SSA_LS, -90, 1), (SSA_RS, 90, 1),
        (SSA_LRS, -140, 1), (SSA_RRS, 140, 1),
        (SSA_LTF, -45, 0.52), (SSA_RTF, 45, 0.52), (SSA_LTR, -135, 0.52), (SSA_RTR, 135, 0.52),
    ].map { (Int($0.0), $0.1, $0.2) }

    var body: some View {
        Canvas { context, size in
            let middle = CGPoint(x: size.width / 2, y: size.height / 2)
            let radius = min(size.width, size.height) / 2 - 19
            for share in [1, 0.52] {
                let r = radius * share
                context.stroke(Path(ellipseIn: CGRect(x: middle.x - r, y: middle.y - r, width: 2 * r, height: 2 * r)),
                               with: .color(.primary.opacity(0.12)), style: StrokeStyle(lineWidth: 1, dash: share < 1 ? [3, 3] : []))
            }
            for s in Self.speakers {
                let a = s.angle * .pi / 180, r = radius * s.distance
                let p = CGPoint(x: middle.x + r * sin(a), y: middle.y - r * cos(a))
                let level = Double(meters.levels[s.channel])
                let glow = 5 + 13 * level
                context.fill(Path(ellipseIn: CGRect(x: p.x - glow, y: p.y - glow, width: 2 * glow, height: 2 * glow)),
                             with: .color(.accentColor.opacity(0.28 * level)))
                let dot = s.distance == 1 ? 5.0 : 4.0
                let shape = Path(ellipseIn: CGRect(x: p.x - dot, y: p.y - dot, width: 2 * dot, height: 2 * dot))
                context.fill(shape, with: .color(.primary.opacity(0.18)))
                context.fill(shape, with: .color(.accentColor.opacity(min(1, level * 1.3))))
            }
            var head = context
            head.translateBy(x: middle.x, y: middle.y)
            head.rotate(by: .degrees(meters.pose.yaw))
            var nose = Path()
            nose.move(to: CGPoint(x: -6, y: -9))
            nose.addLine(to: CGPoint(x: 0, y: -19))
            nose.addLine(to: CGPoint(x: 6, y: -9))
            let shape = Path(ellipseIn: CGRect(x: -12, y: -12, width: 24, height: 24)).union(nose)
            head.fill(shape, with: .color(.primary.opacity(0.75)))
        }
        .opacity(dimmed ? 0.45 : 1)
        .accessibilityHidden(true)
    }
}
