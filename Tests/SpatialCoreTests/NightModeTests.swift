import Foundation
import Testing

@testable import SpatialCore
@testable import SpotifySpatialAudio

private let most = SSA_NIGHT_MOST

/// ISO 226:2003, written from the standard and independent of the filters in Night.c.
private enum EqualLoudness {
    static let table: [(f: Double, a: Double, u: Double, t: Double)] = [
        (31.5, 0.480, -23.0, 59.5), (40, 0.455, -19.1, 51.1), (50, 0.432, -15.9, 44.0), (63, 0.409, -13.0, 37.5),
        (80, 0.387, -10.3, 31.5), (100, 0.367, -8.1, 26.5), (125, 0.349, -6.2, 22.1), (160, 0.330, -4.5, 17.9),
        (200, 0.315, -3.1, 14.4), (250, 0.301, -2.0, 11.4), (315, 0.288, -1.1, 8.6), (400, 0.276, -0.4, 6.2),
        (500, 0.267, 0.0, 4.4), (630, 0.259, 0.3, 3.0), (800, 0.253, 0.5, 2.2), (1000, 0.250, 0.0, 2.4),
        (1250, 0.246, -2.7, 3.5), (1600, 0.244, -4.1, 1.7), (2000, 0.243, -1.0, -1.3), (2500, 0.243, 1.7, -4.2),
        (3150, 0.243, 2.5, -6.0), (4000, 0.242, 1.2, -5.4), (5000, 0.242, -2.1, -1.5), (6300, 0.245, -7.1, 6.0),
        (8000, 0.254, -11.2, 12.6), (10000, 0.271, -10.7, 13.9),
    ]

    /// Sound pressure level that is as loud as 1 kHz at `phon`.
    static func level(_ row: (f: Double, a: Double, u: Double, t: Double), phon: Double) -> Double {
        let part = 4.47e-3 * (pow(10, 0.025 * phon) - 1.15) + pow(0.4 * pow(10, (row.t + row.u) / 10 - 9), row.a)
        return 10 / row.a * log10(part) - row.u + 94
    }

    /// What is missing against 1 kHz when music mixed for 75 phon plays `quiet` dB lower.
    static func missing(_ row: (f: Double, a: Double, u: Double, t: Double), quiet: Double) -> Double {
        level(row, phon: 75 - quiet) - level(row, phon: 75) + quiet
    }
}

/// Runs night mode alone. `early` is the look-ahead; `quiet` may change from block to block.
private func night(_ sound: [Float], early: [Float]? = nil, fs: Double = 48000, block: Int = 256,
                   quiet: (Int) -> Float) -> [Float] {
    let s = ssa_night_create(fs)!
    defer { ssa_night_destroy(s) }
    let early = early ?? sound
    var l = sound, r = sound
    early.withUnsafeBufferPointer { e in l.withUnsafeMutableBufferPointer { l in r.withUnsafeMutableBufferPointer { r in
        for start in stride(from: 0, to: sound.count, by: block) {
            ssa_night_process(s, e.baseAddress! + start, e.baseAddress! + start, l.baseAddress! + start, r.baseAddress! + start,
                              UInt32(min(block, sound.count - start)), quiet(start))
        }
    } } }
    #expect(l == r)
    return l
}

/// The sound as the engine hears it: 43 ms after the look-ahead.
private func delayed(_ x: [Float]) -> [Float] { [Float](repeating: 0, count: 2064) + x.dropLast(2064) }

private func sine(_ f: Double, _ level: Double, seconds: Double) -> [Float] {
    let a = pow(10, level / 20) * 2.0.squareRoot()
    return (0..<Int(seconds * 48000)).map { Float(a * sin(2 * .pi * f * Double($0) / 48000)) }
}

// MARK: - Tone

@Suite struct NightToneTests {
    @Test func theCurvesAreThoseOfTheStandard() {
        // Published values of the 40 phon contour.
        for (f, expected) in [(100.0, 64.4), (1000, 40.0), (10000, 54.3)] {
            let row = EqualLoudness.table.first { $0.f == f }!
            #expect(abs(EqualLoudness.level(row, phon: 40) - expected) < 0.1)
        }
    }

    @Test(arguments: [24000.0, 44100, 48000, 88200, 96000]) func followsEqualLoudness(fs: Double) {
        // A click too faint to need lift or room leaves only the tone.
        var click = [Float](repeating: 0, count: Int(fs))
        click[0] = 0.001
        for quiet in [4.0, 8, 16, 24] {
            let out = night(click, fs: fs) { _ in Float(quiet) }
            func response(_ f: Double) -> (db: Double, degrees: Double) {
                var re = 0.0, im = 0.0
                for (i, v) in out.enumerated() {
                    re += Double(v) * cos(2 * .pi * f * Double(i) / fs)
                    im -= Double(v) * sin(2 * .pi * f * Double(i) / fs)
                }
                return (20 * log10(hypot(re, im) / 0.001), atan2(im, re) * 180 / .pi)
            }
            let middle = response(1000).db
            for row in EqualLoudness.table where row.f < 0.42 * fs {
                let got = response(row.f), want = EqualLoudness.missing(row, quiet: quiet)
                #expect(abs(got.db - middle - want) < 0.6, "\(fs) Hz, \(quiet) dB down, \(row.f) Hz: \(got.db - middle) instead of \(want) dB")
                // Nothing lags far enough to work against the rest of the sound.
                #expect(abs(got.degrees) < 35, "\(row.f) Hz is turned by \(got.degrees)°")
            }
            #expect(abs(middle) < 0.6)
        }
    }

    /// Through the whole engine, so also: the loudness matching does not take the bass back.
    @Test(arguments: outputs) func theBassArrivesAtTheEar(output: ssa_output_type) {
        let (l, r) = song(8), from = 48000 * 3
        func run(_ quiet: Float) -> (out: [Float], personal: Bool) {
            let e = ssa_engine_create(48000, output, nil)!
            defer { ssa_engine_destroy(e) }
            ssa_engine_set_params(e, atrium)
            ssa_engine_set_night(e, quiet)
            waitForRoom(e)
            return (play(e, l, r), ssa_engine_uses_personalized_hrtf(e))
        }
        // macOS changes the listener's profile when AirPods connect or disconnect. Sounds made
        // with different profiles cannot be compared, so start over if that happens on the way.
        var runs = [Float(0), 8, 16, 24].map { (quiet: $0, result: run($0)) }
        for _ in 0..<3 where Set(runs.map(\.result.personal)).count > 1 { runs = runs.map { ($0.quiet, run($0.quiet)) } }
        #expect(Set(runs.map(\.result.personal)).count == 1, "the profile kept changing")
        let plain = runs[0].result.out
        for (quiet, result) in runs.dropFirst() {
            let out = result.out
            func lift(_ f: Float) -> Double { Double(level(out[from...], at: f) - level(plain[from...], at: f)) }
            for f in [50.0, 100, 200, 8000] {
                let row = EqualLoudness.table.first { $0.f == f }!, got = lift(Float(f)) - lift(1000)
                let want = EqualLoudness.missing(row, quiet: Double(quiet))
                #expect(abs(got - want) < 1.5, "output \(output.rawValue), \(quiet) dB down, \(f) Hz: \(got) instead of \(want) dB")
            }
        }
    }
}

// MARK: - Dynamics

@Suite struct NightDynamicsTests {
    private func lift(at level: Double) -> Float {
        let x = sine(1000, level, seconds: 20), out = night(x, early: x) { _ in most }
        return db(rms(out.suffix(48000)) / rms(x.suffix(48000)))
    }

    @Test func quietPassagesComeUpAndLoudOnesStay() {
        let loud = lift(at: -12), middle = lift(at: -29), quiet = lift(at: -45)
        print("NIGHT lift at -12, -29, -45 dBFS: \(loud), \(middle), \(quiet) dB")
        #expect(abs(loud) < 0.7)
        #expect((2.5 ... 4).contains(middle))
        #expect((5.5 ... 7).contains(quiet), "never more than 6 dB, plus what the tone adds")
    }

    @Test func aBeatDoesNotMoveTheRest() {
        // A held note under a loud beat, twice a second. The beat only goes into the look-ahead,
        // so the output shows what it does to the note at every moment, also while it sounds.
        let note = sine(1500, -32, seconds: 16), noise = noise(note.count, seed: 70, gain: 1)
        let beat = note.indices.map { i -> Float in
            let t = Double(i) / 48000, fall = Float(exp(-t.truncatingRemainder(dividingBy: 0.5) / 0.05))
            return note[i] + fall * (0.5 * Float(sin(2 * .pi * 55 * t)) + noise[i])
        }
        let out = night(delayed(note), early: beat) { _ in most }
        // Fifty levels a beat, ten beats, after the first ones have settled.
        let beats = (20..<30).map { beat in (0..<50).map { k -> Float in
            let start = beat * 24000 + k * 480
            return db(rms(out[start..<(start + 480)]))
        } }
        let swing = beats.map { $0.max()! - $0.min()! }.max()!
        let means = beats.map { $0.reduce(0, +) / 50 }, drift = zip(means, means.dropFirst()).map { abs($0 - $1) }.max()!
        print("NIGHT a held note moves by \(swing) dB within a beat, \(drift) dB from beat to beat")
        #expect(swing < 0.7)
        #expect(drift < 0.5)
    }

    @Test func aLoudEntranceIsNotLouderThanItShouldBe() {
        let x = sine(1000, -42, seconds: 12) + sine(1000, -12, seconds: 4)
        let sound = delayed(x), out = night(sound, early: x) { _ in most }, entrance = 12 * 48000 + 2064
        func gain(_ r: Range<Int>) -> Float { db(rms(out[r]) / rms(sound[r])) }
        #expect(gain((entrance - 4800)..<(entrance - 3000)) > 5)
        #expect(gain((entrance + 48)..<(entrance + 480)) < 1.5, "\(gain((entrance + 48)..<(entrance + 480))) dB too loud")
    }
}

// MARK: - Headroom

@Suite struct NightHeadroomTests {
    /// Loud, with a strong 55 Hz kick and clipped, so nothing is left for more bass.
    @Test(arguments: outputs) func addedBassIsNeitherClippedNorSquashed(output: ssa_output_type) {
        let (sl, sr) = song(14)
        func master(_ x: [Float]) -> [Float] {
            x.enumerated().map { i, v in
                let t = Double(i) / 48000, beat = t.truncatingRemainder(dividingBy: 0.5)
                return max(-0.98, min(0.98, 0.8 * v + Float(0.6 * exp(-beat / 0.12) * sin(2 * .pi * 55 * beat))))
            }
        }
        let l = master(sl), r = master(sr)
        func run(_ quiet: Float) -> (out: [Float], worst: Float) {
            let e = ssa_engine_create(48000, output, nil)!
            defer { ssa_engine_destroy(e) }
            ssa_engine_set_params(e, atrium)
            ssa_engine_set_night(e, quiet)
            waitForRoom(e)
            _ = ssa_engine_read_meters(e)
            var limiter: [Float] = []
            let out = play(e, l, r) { limiter.append(db(ssa_engine_read_meters(e).limiter)) }
            return (out, limiter.sorted()[limiter.count / 100])
        }
        let plain = run(0), full = run(most), from = 48000 * 4
        #expect(full.out.allSatisfy { $0.isFinite && abs($0) <= 0.985 })
        func lift(_ f: Float) -> Float { level(full.out[from...], at: f) - level(plain.out[from...], at: f) }
        print("NIGHT output \(output.rawValue): limiter \(plain.worst) -> \(full.worst) dB, 1 kHz \(lift(1000)), 55 Hz \(lift(55)) dB")
        #expect(full.worst > plain.worst - 1, "the limiter works more: \(plain.worst) -> \(full.worst) dB")
        #expect(lift(55) - lift(1000) > 8, "only \(lift(55) - lift(1000)) dB of bass left")
    }

    @Test(arguments: [24000.0, 44100, 48000, 96000]) func staysInRangeAtEveryRate(fs: Double) {
        for output in outputs {
            let e = ssa_engine_create(fs, output, nil)!
            defer { ssa_engine_destroy(e) }
            ssa_engine_set_params(e, ssa_params(surround: 1.5, warmth: 6))
            let x = noise(Int(fs) * 2, seed: 71, gain: 3).map { max(-1, min(1, $0)) }
            for quiet: Float in [most, 0, 5, 1000, -3] {
                ssa_engine_set_night(e, quiet)
                #expect(play(e, x, x.reversed()).allSatisfy { $0.isFinite && abs($0) <= 0.985 })
            }
            #expect(ssa_engine_read_meters(e).renderErrors == 0)
        }
    }
}

// MARK: - Switching

@Suite struct NightSwitchingTests {
    /// Bends of a pure tone that the tone itself does not have are clicks.
    @Test(arguments: [60.0, 1000]) func everyChangeGlides(f: Double) {
        let seconds = 0.8, x = sine(f, -20, seconds: 8 * seconds)
        // On, volume up, volume down, normal, unknown device, off, on, off.
        let steps: [Float] = [24, 6, 24, 0, 12, 0, 16, 0], each = Int(seconds * 48000)
        // The first block is off, as when the switch is pressed while music plays.
        let out = night(x) { $0 < 9600 ? 0 : steps[$0 / each] }
        func bend(_ y: [Float], _ i: Int) -> Float {
            let w = Float(2 * cos(2 * .pi * f / 48000)) // zero for a pure tone of constant level
            return abs(y[i + 1] - w * y[i] + y[i - 1])
        }
        let click = (1..<(x.count - 1)).map { bend(out, $0) }.max()!, loudest = out.map(abs).max()!
        #expect(db(click / loudest) < -56, "click at \(db(click / loudest)) dB")
        // Halfway after about 0.1 s, not at once.
        func level(_ from: Int) -> Float { db(rms(out[from..<(from + 1600)]) / rms(x[from..<(from + 1600)])) }
        if f == 60 {
            let before = level(8000 - 1600), soon = level(9600 + 480), late = level(each - 1600)
            #expect(abs(before) < 0.01 && late > 7)
            #expect(soon < 0.5 * late, "\(soon) dB after 10 ms")
        }
    }

    @Test func offAgainIsOffCompletely() {
        let x = noise(48000 * 4, seed: 72), out = night(x) { $0 < 48000 ? most : 0 }
        let on = out[0..<48000] != x[0..<48000], off = out[(48000 * 5 / 2)...] == x[(48000 * 5 / 2)...]
        #expect(on && off)
    }

    @Test func blockSizeHardlyMatters() {
        let x = noise(48000 * 2, seed: 73)
        let a = night(x, block: 256) { _ in 16 }, b = night(x, block: 100) { _ in 16 }
        #expect(abs(db(rms(a.suffix(48000)) / rms(b.suffix(48000)))) < 0.1)
    }
}

// MARK: - Cost

@Suite struct NightCostTests {
    @Test func costsNextToNothing() {
        let x = noise(48000 * 20, seed: 74)
        let load: Double = ContinuousClock().measure { _ = night(x) { _ in most } } / Duration.seconds(20)
        print("NIGHT CPU load: \(String(format: "%.3f", load * 100)) % of one core")
        #expect(load < 0.02)
    }
}

// MARK: - Off is identical to main

/// The engine as it was before night mode, compiled from the sources in the git history.
private final class MainEngine {
    static let commit = "c800179b"
    typealias Create = @convention(c) (Double, ssa_output_type, UnsafeMutablePointer<OSStatus>?) -> OpaquePointer?
    typealias Destroy = @convention(c) (OpaquePointer?) -> Void
    typealias SetParams = @convention(c) (OpaquePointer, ssa_params) -> Void
    typealias SetFlag = @convention(c) (OpaquePointer, Bool) -> Void
    typealias SetHead = @convention(c) (OpaquePointer, Float, Float, Float) -> Void
    typealias Process = @convention(c) (OpaquePointer, UnsafePointer<Float>, UnsafePointer<Float>,
                                        UnsafeMutablePointer<Float>, UnsafeMutablePointer<Float>, UInt32) -> Void
    let create: Create, destroy: Destroy, setParams: SetParams, setBypass: SetFlag, setHead: SetHead, process: Process

    static let shared = Result { try MainEngine() }

    struct Failure: Error, CustomStringConvertible { let description: String }

    private static func run(_ tool: String, _ arguments: [String], to file: URL? = nil) throws {
        let p = Foundation.Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = arguments
        if let file {
            FileManager.default.createFile(atPath: file.path, contents: nil)
            p.standardOutput = try FileHandle(forWritingTo: file)
        }
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw Failure(description: "\(tool) \(arguments) failed. This test needs commit \(commit) in the git history") }
    }

    private init() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("ssa-main-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: work.appendingPathComponent("include"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        for name in ["Engine.c", "Upmixer.c", "include/SpatialCore.h"] {
            try Self.run("/usr/bin/git", ["-C", root.path, "show", "\(Self.commit):Sources/SpatialCore/\(name)"], to: work.appendingPathComponent(name))
        }
        let library = work.appendingPathComponent("main.dylib").path
        // The flags of Package.swift.
        try Self.run("/usr/bin/xcrun", ["clang", "-O3", "-ffast-math", "-fno-finite-math-only", "-mmacosx-version-min=14.4", "-dynamiclib", "-o", library,
                                        work.appendingPathComponent("Engine.c").path, work.appendingPathComponent("Upmixer.c").path]
            + ["Accelerate", "AudioToolbox", "CoreAudio", "CoreFoundation"].flatMap { ["-framework", $0] })
        guard let handle = dlopen(library, RTLD_NOW | RTLD_LOCAL) else { throw Failure(description: String(cString: dlerror())) }
        guard dlsym(handle, "ssa_engine_set_night") == nil else { throw Failure(description: "\(Self.commit) already has night mode") }
        func load<T>(_ name: String, as type: T.Type) -> T { unsafeBitCast(dlsym(handle, name)!, to: type) }
        create = load("ssa_engine_create", as: Create.self)
        destroy = load("ssa_engine_destroy", as: Destroy.self)
        setParams = load("ssa_engine_set_params", as: SetParams.self)
        setBypass = load("ssa_engine_set_bypass", as: SetFlag.self)
        setHead = load("ssa_engine_set_head", as: SetHead.self)
        process = load("ssa_engine_process", as: Process.self)
    }
}

@Suite struct NightOffTests {
    /// Plays the same music through both engines, with changes on the way.
    private func compare(_ output: ssa_output_type, fs: Double, warmth: Float, gain: Float,
                         night: (Double) -> Float) throws -> (main: [Float], now: [Float], limiter: Float) {
        let main = try MainEngine.shared.get()
        let a = try #require(main.create(fs, output, nil)), b = try #require(ssa_engine_create(fs, output, nil))
        defer { main.destroy(a); ssa_engine_destroy(b) }
        let (l, r) = song(4), blocks = [480, 512, 37, 1024, 256]
        let left = l.map { max(-1, min(1, $0 * gain)) }, right = r.map { max(-1, min(1, $0 * gain)) }
        var outA = [Float](repeating: 0, count: left.count), outB = outA, unusedA = outA, unusedB = outA
        let p = ssa_params(surround: 1.2, warmth: warmth)
        main.setParams(a, p)
        ssa_engine_set_params(b, p)
        ssa_engine_set_night(b, night(0))
        // Both load Apple's room in the background. Until it is there they may differ.
        let silence = [Float](repeating: 0, count: 480)
        for _ in 0..<(output == SSA_OUTPUT_HEADPHONES ? 150 : 1) {
            main.process(a, silence, silence, &outA, &unusedA, 480)
            ssa_engine_process(b, silence, silence, &outB, &unusedB, 480)
            usleep(10_000)
        }
        var pos = 0, k = 0
        while pos < left.count {
            let n = min(blocks[k % blocks.count], left.count - pos), t = Double(pos) / fs
            k += 1
            let original = (1.0 ..< 1.3).contains(t), yaw = Float(t * 20)
            main.setBypass(a, original)
            ssa_engine_set_bypass(b, original)
            main.setHead(a, yaw, 5, -3)
            ssa_engine_set_head(b, yaw, 5, -3)
            ssa_engine_set_night(b, night(t))
            left.withUnsafeBufferPointer { l in right.withUnsafeBufferPointer { r in
                func out(_ x: inout [Float], _ y: inout [Float], _ run: (UnsafeMutablePointer<Float>, UnsafeMutablePointer<Float>) -> Void) {
                    x.withUnsafeMutableBufferPointer { x in y.withUnsafeMutableBufferPointer { y in run(x.baseAddress! + pos, y.baseAddress! + pos) } }
                }
                out(&outA, &unusedA) { main.process(a, l.baseAddress! + pos, r.baseAddress! + pos, $0, $1, UInt32(n)) }
                out(&outB, &unusedB) { ssa_engine_process(b, l.baseAddress! + pos, r.baseAddress! + pos, $0, $1, UInt32(n)) }
            } }
            pos += n
        }
        return (outA + unusedA, outB + unusedB, ssa_engine_read_meters(b).limiter)
    }

    /// Apple's FFT rounds the last bit differently if its memory does not start at a multiple of
    /// 64 bytes, which was up to the system in main. So main differs even from itself now and
    /// then, by less than -80 dB. New engines get new memory. Anything that night mode leaves behind
    /// would differ every time.
    private func onceIdentical(_ run: () throws -> (ArraySlice<Float>, ArraySlice<Float>)) rethrows -> Bool {
        for attempt in 1...8 {
            let (main, now) = try run()
            if zip(main, now).allSatisfy({ $0.bitPattern == $1.bitPattern }) { return true }
            let difference = db(zip(main, now).map { abs($0 - $1) }.max()!)
            print("NIGHT off against main, attempt \(attempt): largest difference \(difference) dB")
            if difference > -80 { return false }
        }
        return false
    }

    @Test(arguments: outputs, [24000.0, 44100, 48000, 96000]) func offIsMainBitForBit(output: ssa_output_type, fs: Double) throws {
        for (warmth, gain) in [(Float(0), Float(1)), (4.2, 3)] { // the second one drives the limiter
            let identical = try onceIdentical {
                let (main, now, _) = try compare(output, fs: fs, warmth: warmth, gain: gain) { _ in 0 }
                let audible = rms(main[...]) > 0.02
                #expect(audible)
                return (main[...], now[...])
            }
            #expect(identical)
        }
    }

    /// The comparison has to notice night mode, and nothing may be left of it after switching off.
    /// Quiet enough for the limiter to rest: once it has worked it stays at 0.9999, as in main, so
    /// the extra peaks of night mode would show for ever, by 0.001 dB.
    @Test func switchedOffAgainIsMainBitForBit() throws {
        let identical = try onceIdentical {
            let (main, now, limiter) = try compare(SSA_OUTPUT_HEADPHONES, fs: 48000, warmth: 0, gain: 0.3) { $0 < 0.8 ? 16 : 0 }
            let during = 9600..<38400, after = (48000 * 5 / 2)..<(48000 * 4)
            let heard = zip(main[during], now[during]).map { abs($0 - $1) }.max()!
            #expect(heard > 0.03)
            #expect(limiter == 1)
            return (main[after], now[after])
        }
        #expect(identical)
    }
}

// MARK: - Volume and settings

@Suite struct NightSettingsTests {
    @Test func theVolumeControlDecides() {
        for (volume, expected) in [(1.0, 0.0), (0.9375, 0), (0.75, 0), (0.625, 8), (0.5, 16), (0.375, 24), (0.1, 24), (0, 24)] {
            #expect(NightMode.quiet(volume: volume) == expected, "volume \(volume)")
        }
        #expect(NightMode.quiet(volume: nil) == 12)
        #expect(NightMode.quiet(volume: .nan) == 12)
    }

    @Test func offMeansOffAtEveryVolume() {
        var s = Settings()
        for volume in [0, 0.3, 1, nil] { #expect(s.quiet(at: volume) == 0) }
        s.nightMode = true
        #expect(s.quiet(at: 0.5) == 16)
        #expect(s.quiet(at: 0.8) == 0)
    }

    @Test func settingsOfVersion401StillLoad() throws {
        let saved = #"{"isOn":true,"immersion":1.2,"warmth":0.4,"headTracking":false,"output":"headphones","apps":{"com.apple.Music":true}}"#
        let name = "night-mode-test-" + UUID().uuidString, defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(Data(saved.utf8), forKey: "settings")
        var s = Settings.load(from: defaults)
        #expect(!s.nightMode)
        #expect(s.isOn && s.immersion == 1.2 && s.warmth == 0.4 && !s.headTracking && s.output == .headphones)
        #expect(s.apps == ["com.apple.Music": true])
        s.nightMode = true
        s.save(to: defaults)
        #expect(Settings.load(from: defaults) == s)
    }
}
