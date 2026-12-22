import AppKit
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
        let playing = Snapshot(status: .active, outputName: "AirPods Pro", personalized: true, headTracked: true, apps: Self.apps)
        model = AppModel(showing: playing, levels: Array(repeating: 0.5, count: 12), pose: HeadPose())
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

    private func draw() -> NSBitmapImageRep {
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        let image = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: image)
        if let folder = ProcessInfo.processInfo.environment["PANEL_IMAGES"] {
            let file = URL(fileURLWithPath: folder).appendingPathComponent("\(model.settings.preset)-\(Int(model.settings.immersion * 100)).png")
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
        model.settings.preset = .immersive
        let before = draw()
        for value in [0.99, 0.5, 0.07, 1.5, 0] {
            model.settings.immersion = value
            let box = changed(before, draw())
            #expect(!box.isNull && box.height < 24, "immersion \(value) changed \(box)")
        }
        model.settings.immersion = 1
        for value in [0.99, 2, 0] {
            model.settings.height = value
            let box = changed(before, draw())
            #expect(!box.isNull && box.height < 24, "height \(value) changed \(box)")
        }
    }

    @Test func choosingAPresetKeepsThePanelInPlace() {
        model.settings.preset = .immersive
        let before = draw(), size = host.fittingSize
        for preset in Preset.allCases {
            model.settings.preset = preset
            let box = changed(before, draw())
            #expect(host.fittingSize == size)
            #expect(box.isNull || (box.minX >= 15 && box.maxX <= size.width - 15), "\(preset) changed \(box)")
            // The status line at the top differs between the two kinds of presets.
            if preset.mode == Preset.immersive.mode { #expect(box.isNull || box.height < 60, "\(preset) changed \(box)") }
        }
    }
}
