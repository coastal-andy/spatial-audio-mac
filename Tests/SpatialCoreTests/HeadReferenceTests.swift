import CoreAudio
import Foundation
import Testing

@testable import SpotifySpatialAudio

@Suite struct HeadReferenceTests {
    private let step = 0.02

    private func hold(_ r: inout HeadReference, _ pose: HeadPose, seconds: Double) -> HeadPose {
        var out = HeadPose()
        for _ in 0..<Int(seconds / step) { out = r.update(pose, dt: step) }
        return out
    }

    @Test func firstPoseIsTheFront() {
        var r = HeadReference()
        #expect(r.update(HeadPose(yaw: 130, pitch: 12, roll: -4), dt: step) == HeadPose())
    }

    @Test func quickTurnKeepsTheStageInPlace() {
        var r = HeadReference()
        _ = hold(&r, HeadPose(), seconds: 1)
        let out = hold(&r, HeadPose(yaw: 45), seconds: 1)
        #expect(abs(out.yaw - 45) < 3)
    }

    @Test func stageFollowsWhenTheHeadStaysTurned() {
        var r = HeadReference()
        _ = hold(&r, HeadPose(), seconds: 1)
        #expect(abs(hold(&r, HeadPose(yaw: 60, pitch: -20), seconds: 12).yaw) < 2)
    }

    @Test func turningThroughTheBackDoesNotJump() {
        var r = HeadReference()
        _ = r.update(HeadPose(yaw: 175), dt: step)
        let out = r.update(HeadPose(yaw: -175), dt: step)
        #expect(abs(out.yaw - 10) < 0.5)
    }

    @Test func recenterMakesTheCurrentDirectionTheFront() {
        var r = HeadReference()
        _ = hold(&r, HeadPose(), seconds: 1)
        r.recenter()
        #expect(r.update(HeadPose(yaw: 80), dt: step) == HeadPose())
    }
}

@Suite struct SettingsTests {
    @Test func survivesSavingAndLoading() throws {
        let name = "SpotifySpatialAudioTests"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(Settings.load(from: defaults) == Settings())
        var s = Settings()
        s.preset = .cinema
        s.immersion = 0.7
        s.warmth = 0.4
        s.output = .speakers
        s.save(to: defaults)
        #expect(Settings.load(from: defaults) == s)
    }

    @Test func immersionZeroKeepsOnlyTheFrontStage() {
        for preset in Preset.allCases {
            var s = Settings()
            s.preset = preset
            s.immersion = 0
            let p = s.params
            #expect(p.wide == 0 && p.surround == 0 && p.height == 0 && p.reflect == 0 && p.room == 0)
        }
    }

    @Test func outputKindIsDetected() {
        #expect(OutputDevice.kind(transport: kAudioDeviceTransportTypeBluetooth, uid: "x") == .headphones)
        #expect(OutputDevice.kind(transport: kAudioDeviceTransportTypeBuiltIn, uid: "BuiltInSpeakerDevice") == .builtInSpeakers)
        #expect(OutputDevice.kind(transport: kAudioDeviceTransportTypeBuiltIn, uid: "BuiltInHeadphoneOutputDevice") == .headphones)
        #expect(OutputDevice.kind(transport: kAudioDeviceTransportTypeHDMI, uid: "x") == .externalSpeakers)
    }
}
