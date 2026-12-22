import Foundation
import Testing

@testable import SpotifySpatialAudio

@Suite struct AudioAppsTests {
    private func decide(_ id: String, _ choice: Bool? = nil, mic: Bool = false, elsewhere: Bool = false) -> Treatment {
        .decide(bundleID: id, choice: choice, usesMicrophone: mic, playsElsewhere: elsewhere)
    }

    @Test func everyAppIsSpatialUnlessThereIsAReason() {
        #expect(decide("com.spotify.client") == .spatial)
        #expect(decide("com.apple.Safari") == .spatial)
        #expect(decide("com.apple.Music") == .leftAlone(.dolbyAtmos))
        #expect(decide("com.apple.TV") == .leftAlone(.dolbyAtmos))
        #expect(decide("us.zoom.xos") == .leftAlone(.call))
    }

    @Test func aCallInTheBrowserIsLeftAlone() {
        #expect(decide("com.google.Chrome", mic: true) == .leftAlone(.microphone))
    }

    @Test func theListenerDecidesLast() {
        #expect(decide("com.spotify.client", false) == .leftAlone(.choice))
        #expect(decide("com.apple.Music", true) == .spatial)
        #expect(decide("com.google.Chrome", true, mic: true) == .spatial)
        // Except that sound sent to another output is never moved.
        #expect(decide("com.spotify.client", true, elsewhere: true) == .leftAlone(.otherOutput))
    }

    @Test func helpersBelongToTheirApp() {
        #expect(AppResolver.outermostApp(in: "/Applications/Google Chrome.app/Contents/Frameworks/G.framework/Helpers/Google Chrome Helper.app/Contents/MacOS/x") == "/Applications/Google Chrome.app")
        #expect(AppResolver.outermostApp(in: "/System/Applications/Music.app/Contents/MacOS/Music") == "/System/Applications/Music.app")
        #expect(AppResolver.outermostApp(in: "/System/Library/CoreServices/ControlCenter.app/Contents/MacOS/ControlCenter") == nil)
        #expect(AppResolver.outermostApp(in: "/usr/sbin/systemsoundserverd") == nil)
    }

    @Test func settingsFromTheSpotifyVersionStillLoad() throws {
        let old = #"{"headTracking":true,"immersion":1.5,"preset":"cinema","height":0.5,"output":"speakers","isOn":false}"#
        let s = try JSONDecoder().decode(Settings.self, from: Data(old.utf8))
        #expect(s.preset == .direct, "direct is the standard since version 4")
        #expect(s.immersion == 1.5 && s.height == 0.5 && s.output == .speakers && !s.isOn)
        #expect(s.apps.isEmpty)
    }

    @Test func aRemovedPresetKeepsTheOtherSettings() throws {
        let old = #"{"version":2,"preset":"studio","immersion":0.6,"warmth":0.3,"isOn":true}"#
        let s = try JSONDecoder().decode(Settings.self, from: Data(old.utf8))
        #expect(s.preset == .direct && s.immersion == 0.6 && s.warmth == 0.3)
    }

    @Test @MainActor func switchingBackRemovesTheChoice() {
        let model = AppModel(showing: Snapshot(), levels: [], pose: HeadPose())
        var app = AudioApp(id: "com.spotify.client", name: "Spotify", path: "/")
        model.setSpatial(false, for: app)
        #expect(model.settings.apps == ["com.spotify.client": false])
        app.treatment = .leftAlone(.choice)
        model.setSpatial(true, for: app)
        #expect(model.settings.apps.isEmpty)
        app.treatment = .leftAlone(.microphone)
        model.setSpatial(true, for: app)
        #expect(model.settings.apps == ["com.spotify.client": true])
    }

    @Test func scanningTheRealSystemWorks() {
        let result = AudioAppScanner().scan(output: OutputDevice.current()?.selected, choices: [:])
        #expect(Set(result.captured).count == result.captured.count)
        #expect(Set(result.apps.map(\.id)).count == result.apps.count)
        for app in result.apps where app.id == "com.apple.Music" { #expect(app.treatment == .leftAlone(.dolbyAtmos)) }
        print("SCAN \(result.captured.count) captured; listed: \(result.apps.map { "\($0.name) \($0.isPlaying) \($0.treatment)" })")
    }
}
