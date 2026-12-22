import AppKit
import SpatialCore
import SwiftUI
import Testing

@testable import SpotifySpatialAudio

/// Draws the real panel offscreen and checks which parts of it move.
@MainActor @Suite struct PanelLayoutTests {
    private let model: AppModel
    private let host: NSView
    private let window: NSWindow

    init() {
        _ = NSApplication.shared
        let playing = Snapshot(status: .active, outputName: "AirPods Pro", volume: 0.9, personalized: true, headTracked: true, apps: Self.apps)
        model = AppModel(showing: playing, levels: Array(repeating: 0.5, count: Int(SSA_BED_CHANNELS)), pose: HeadPose())
        let view = NSHostingView(rootView: ContentView(model: model).background(Color(nsColor: .windowBackgroundColor)))
        window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -5000, y: -5000), size: view.fittingSize),
                          styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        host = view
    }

    private static let apps = [
        AudioApp(id: "com.apple.Safari", name: "Safari", path: "/Applications/Safari.app", isPlaying: true),
        AudioApp(id: "com.spotify.client", name: "Spotify", path: "/Applications/Spotify.app", isPlaying: true),
        AudioApp(id: "com.apple.FaceTime", name: "FaceTime", path: "/System/Applications/FaceTime.app", treatment: .leftAlone(.call)),
        AudioApp(id: "com.apple.Music", name: "Music", path: "/System/Applications/Music.app", treatment: .leftAlone(.dolbyAtmos)),
        AudioApp(id: "com.apple.TV", name: "TV", path: "/System/Applications/TV.app", treatment: .leftAlone(.dolbyAtmos)),
    ]

    @Test func theAppsPageKeepsThePanelSize() throws {
        let page = NSHostingView(rootView: ContentView(model: model, showingApps: true).background(Color(nsColor: .windowBackgroundColor)))
        #expect(page.fittingSize == host.fittingSize)
        if let folder = ProcessInfo.processInfo.environment["PANEL_IMAGES"] {
            window.contentView = page
            page.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            let image = try #require(page.bitmapImageRepForCachingDisplay(in: page.bounds))
            page.cacheDisplay(in: page.bounds, to: image)
            try image.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder + "/apps.png"))
        }
    }

    private func draw(as name: String? = nil) -> NSBitmapImageRep {
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        let image = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: image)
        if let folder = ProcessInfo.processInfo.environment["PANEL_IMAGES"] {
            let file = URL(fileURLWithPath: folder).appendingPathComponent("panel-\(name ?? "\(Int(model.settings.immersion * 100))").png")
            try? image.representation(using: .png, properties: [:])?.write(to: file)
        }
        return image
    }

    /// The smallest rectangle, in points, that contains every changed pixel.
    private func changed(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep) -> CGRect {
        let n = a.bitsPerPixel / 8, scale = CGFloat(a.pixelsWide) / host.bounds.width
        var box = CGRect.null
        for y in 0..<a.pixelsHigh {
            let p = a.bitmapData! + y * a.bytesPerRow, q = b.bitmapData! + y * b.bytesPerRow
            for x in 0..<a.pixelsWide where (0..<n).contains(where: { abs(Int(p[x * n + $0]) - Int(q[x * n + $0])) > 6 }) {
                box = box.union(CGRect(x: CGFloat(x) / scale, y: CGFloat(y) / scale, width: 1 / scale, height: 1 / scale))
            }
        }
        return box
    }

    @Test func aSliderMovesNothingButItsOwnRow() {
        let before = draw()
        for value in [0.99, 0.5, 0.07, 1.5, 0] {
            model.settings.immersion = value
            let box = changed(before, draw())
            #expect(!box.isNull && box.height < 24, "immersion \(value) changed \(box)")
        }
        model.settings.immersion = 1
        for value in [0.99, 0.4] {
            model.settings.warmth = value
            let box = changed(before, draw())
            #expect(!box.isNull && box.height < 24, "warmth \(value) changed \(box)")
        }
    }
    @Test func nightModeMovesNothingButItsOwnRow() {
        model.settings.immersion = 1
        model.settings.warmth = 0.4
        let before = draw(as: "night-off")
        model.settings.nightMode = true
        for volume in [0.9, 0.3, nil] {
            model.show(volume: volume)
            let box = changed(before, draw(as: "night-\(volume.map { "\(Int($0 * 100))" } ?? "unknown")"))
            #expect(!box.isNull && box.height < 40, "volume \(String(describing: volume)) changed \(box)")
        }
        // Offscreen pictures keep drawing a system switch the way it started, so ask the switch
        // itself, and take the picture from a new panel.
        func switches(_ view: NSView) -> [NSSwitch] { ((view as? NSSwitch).map { [$0] } ?? []) + view.subviews.flatMap(switches) }
        #expect(switches(host).map(\.state) == [.on, .on, .on], "app, night mode, head tracking")
        if let folder = ProcessInfo.processInfo.environment["PANEL_IMAGES"] {
            model.show(volume: 0.3)
            let fresh = NSHostingView(rootView: ContentView(model: model).background(Color(nsColor: .windowBackgroundColor)))
            window.contentView = fresh
            fresh.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            let image = fresh.bitmapImageRepForCachingDisplay(in: fresh.bounds)!
            fresh.cacheDisplay(in: fresh.bounds, to: image)
            try? image.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder + "/panel.png"))
        }
    }
}
