import AudioToolbox
import Foundation
import Testing

@testable import SpatialCore
@testable import SpotifySpatialAudio

// MARK: - Signals

private struct Noise {
    var state: UInt64
    init(_ seed: UInt64) { state = seed &* 0x9E37_79B9_7F4A_7C15 | 1 }
    mutating func next() -> Float {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return Float(Double(state) / Double(UInt64.max) * 2 - 1)
    }
}

private func noise(_ count: Int, seed: UInt64, gain: Float = 0.2) -> [Float] {
    var n = Noise(seed)
    // Low-passed, so the spectrum is closer to music than white noise is.
    var lp: Float = 0
    return (0..<count).map { _ in
        lp += 0.25 * (n.next() - lp)
        return lp * gain * 2.5
    }
}

private func db(_ x: Float) -> Float { 20 * log10(max(x, 1e-9)) }

private func rms(_ x: ArraySlice<Float>) -> Float {
    (x.reduce(0) { $0 + $1 * $1 } / Float(max(x.count, 1))).squareRoot()
}

private let neutral = ssa_params(center: 0, wide: 0, surround: 0, height: 0, reflect: 0, lfe: 0, room: 0, decay: 0.4, warmth: 0)
private let immersive = ssa_params(center: 0.5, wide: 0.4, surround: 1, height: 0.9, reflect: 0.2, lfe: 0.3, room: 0.2, decay: 0.45, warmth: 0)

private func upmix(_ l: [Float], _ r: [Float], _ params: ssa_params, fs: Double = 48000, blocks: [Int] = [256]) -> (bed: [[Float]], latency: Int) {
    let u = ssa_upmixer_create(fs)!
    defer { ssa_upmixer_destroy(u) }
    let bed = (0..<Int(SSA_BED_CHANNELS)).map { _ in UnsafeMutablePointer<Float>.allocate(capacity: l.count) }
    defer { bed.forEach { $0.deallocate() } }
    var p = params
    var pos = 0, k = 0
    while pos < l.count {
        let n = min(blocks[k % blocks.count], l.count - pos)
        k += 1
        let at = bed.map { $0 + pos }
        l.withUnsafeBufferPointer { lp in
            r.withUnsafeBufferPointer { rp in
                at.withUnsafeBufferPointer { ssa_upmixer_process(u, lp.baseAddress! + pos, rp.baseAddress! + pos, $0.baseAddress!, UInt32(n), &p) }
            }
        }
        pos += n
    }
    return (bed.map { Array(UnsafeBufferPointer(start: $0, count: l.count)) }, Int(ssa_upmixer_latency(u)))
}

private func render(_ l: [Float], _ r: [Float], _ params: ssa_params, fs: Double = 48000,
                    output: ssa_output_type = SSA_OUTPUT_HEADPHONES,
                    configure: (OpaquePointer) -> Void = { _ in }) -> (l: [Float], r: [Float], latency: Int, meters: ssa_meters) {
    var error: OSStatus = 0
    let e = ssa_engine_create(fs, output, &error)!
    defer { ssa_engine_destroy(e) }
    ssa_engine_set_params(e, params)
    configure(e)
    var outL = [Float](repeating: 0, count: l.count), outR = outL
    ssa_engine_process(e, l, r, &outL, &outR, UInt32(l.count))
    return (outL, outR, Int(ssa_engine_latency(e)), ssa_engine_read_meters(e))
}

// MARK: - Upmixer

@Suite struct UpmixerTests {
    @Test(arguments: [24000.0, 44100, 48000, 96000])
    func neutralSettingsReproduceTheInput(fs: Double) {
        let l = noise(40000, seed: 1), r = noise(40000, seed: 2)
        let (bed, lat) = upmix(l, r, neutral, fs: fs)
        let error = zip(bed[0][(2 * lat)...], l[lat...]).map { abs($0 - $1) }.max()!
        #expect(db(error) < -90, "max error \(db(error)) dB")
        for c in 2..<bed.count { #expect(rms(bed[c][...]) < 1e-6, "channel \(c) should be silent") }
    }

    @Test func blockSizeDoesNotChangeTheResult() {
        let l = noise(30000, seed: 3), r = noise(30000, seed: 4)
        let a = upmix(l, r, immersive, blocks: [256]).bed
        let b = upmix(l, r, immersive, blocks: [1, 17, 511, 1024, 480, 3]).bed
        for c in a.indices { #expect(a[c] == b[c], "channel \(c) differs") }
    }

    @Test func vocalsGoToTheCentreSpeaker() {
        let v = noise(96000, seed: 5)
        var p = neutral
        p.center = 1
        let bed = upmix(v, v, p).bed
        let tail = 48000..<96000
        #expect(rms(bed[SSA_C][tail]) > 8 * rms(bed[SSA_L][tail]))
        // Folding the centre back down must give the original.
        let lat = 2048
        let err = tail.map { abs(bed[SSA_L][$0] + 0.70710678 * bed[SSA_C][$0] - v[$0 - lat]) }.max()!
        #expect(db(err) < -80)
    }

    @Test func ambienceGoesAroundAndDirectSoundStaysInFront() {
        let a = noise(96000, seed: 6), b = noise(96000, seed: 7)
        var p = neutral
        p.surround = 1
        p.height = 1
        let tail = 48000..<96000
        let wide = upmix(a, b, p).bed, mono = upmix(a, a, p).bed
        for c in [SSA_LS, SSA_RS, SSA_LRS, SSA_RRS, SSA_LTF, SSA_RTF, SSA_LTR, SSA_RTR] {
            #expect(db(rms(wide[c][tail]) / rms(a[tail])) > -14, "ambience missing in channel \(c)")
            #expect(db(rms(mono[c][tail]) / rms(a[tail])) < -40, "direct sound leaks into channel \(c)")
        }
    }

    @Test func hardPannedSoundWrapsToItsOwnSide() {
        let g = noise(96000, seed: 8), silence = [Float](repeating: 0, count: 96000)
        var p = neutral
        p.wide = 0.5
        let bed = upmix(g, silence, p).bed, tail = 48000..<96000
        #expect(db(rms(bed[SSA_LS][tail]) / rms(g[tail])) > -9)
        #expect(rms(bed[SSA_RS][tail]) < 1e-5)
    }

    @Test func bassStaysInFront() {
        let n = 96000
        let l = (0..<n).map { 0.3 * sin(2 * Float.pi * 50 * Float($0) / 48000) }
        let r = (0..<n).map { 0.3 * cos(2 * Float.pi * 50 * Float($0) / 48000) }
        var p = immersive
        p.room = 0
        let bed = upmix(l, r, p).bed, tail = 48000..<96000
        for c in 4..<12 { #expect(db(rms(bed[c][tail]) / rms(l[tail])) < -30, "bass in channel \(c)") }
    }

    @Test func roomReverbDecaysAtTheRequestedRate() {
        var click = [Float](repeating: 0, count: 96000)
        for i in 1000..<1400 { click[i] = Float.random(in: -0.5...0.5) }
        var p = neutral
        p.room = 1
        p.decay = 0.6
        let bed = upmix(click, click, p).bed, c = SSA_LS
        let early = rms(bed[c][(5000)..<(9800)]), late = rms(bed[c][(5000 + 14400)..<(9800 + 14400)])
        // 0.3 s later a 0.6 s reverb must be about 30 dB down; damping makes it a little faster.
        #expect(early > 1e-3)
        #expect((-48 ... -26).contains(db(late / early)), "fell \(db(late / early)) dB")
    }
}

// MARK: - Engine

@Suite struct EngineTests {
    @Test(arguments: [24000.0, 44100, 48000, 96000])
    func loudnessMatchesTheOriginal(fs: Double) {
        let n = Int(fs * 8)
        let common = noise(n, seed: 9), a = noise(n, seed: 10), b = noise(n, seed: 11)
        let l = zip(common, a).map { $0 + 0.5 * $1 }, r = zip(common, b).map { $0 + 0.5 * $1 }
        let out = render(l, r, immersive, fs: fs)
        let from = Int(fs * 6)
        let change = db((rms(out.l[from...]) + rms(out.r[from...])) / (rms(l[from...]) + rms(r[from...])))
        #expect(abs(change) < 1.5, "level changed by \(change) dB")
        #expect(out.meters.renderErrors == 0)
    }

    @Test func bypassIsTheOriginalSignal() {
        let l = noise(48000, seed: 12), r = noise(48000, seed: 13)
        let out = render(l, r, immersive) { ssa_engine_set_bypass($0, true) }
        // Skip the start: the fade-in and the switch to bypass happen there.
        let err = (10000..<48000).map { max(abs(out.l[$0] - l[$0 - out.latency]), abs(out.r[$0] - r[$0 - out.latency])) }.max()!
        #expect(db(err) < -80, "error \(db(err)) dB")
    }

    /// Level around one frequency, through a resonator about half an octave wide.
    private func level(_ x: ArraySlice<Float>, at f: Float) -> Float {
        let w = 2 * Float.pi * f / 48000, alpha = sin(w) / 6, a0 = 1 + alpha
        let b = alpha / a0, a1 = -2 * cos(w) / a0, a2 = (1 - alpha) / a0
        var x1: Float = 0, x2: Float = 0, y1: Float = 0, y2: Float = 0, sum: Float = 0
        for v in x {
            let y = b * (v - x2) - a1 * y1 - a2 * y2
            (x2, x1, y2, y1) = (x1, v, y1, y)
            sum += y * y
        }
        return 10 * log10(sum)
    }

    /// Strong mono lows, a centred part and wide ambience, as in most songs.
    private func song(_ seconds: Int) -> ([Float], [Float]) {
        let n = 48000 * seconds, mid = noise(n, seed: 40), a = noise(n, seed: 41, gain: 0.12), b = noise(n, seed: 42, gain: 0.12)
        var bass: Float = 0
        let low = noise(n, seed: 43, gain: 1.5).map { v -> Float in bass += 0.015 * (v - bass); return bass }
        return ((0..<n).map { low[$0] + mid[$0] + a[$0] }, (0..<n).map { low[$0] + mid[$0] + b[$0] })
    }

    @Test(arguments: Preset.allCases.filter { $0.mode == SSA_MODE_BED }) func theToneStaysThatOfTheOriginal(preset: Preset) {
        let (l, r) = song(12)
        var settings = Settings()
        settings.preset = preset
        var params = settings.params
        params.warmth = 0
        let out = render(l, r, params), t = (48000 * 6)..<(48000 * 12)
        for f: Float in [45, 63, 80, 125, 250, 400, 800, 3000] {
            let change = (level(out.l[t], at: f) + level(out.r[t], at: f) - level(l[t], at: f) - level(r[t], at: f)) / 2
            #expect(abs(change) < 1.3, "\(preset): \(Int(f)) Hz changed by \(change) dB")
        }
    }

    @Test func warmthLiftsOnlyTheLows() {
        let (l, r) = song(12)
        var warm = immersive
        warm.warmth = 6
        let plain = render(l, r, immersive), out = render(l, r, warm), t = (48000 * 6)..<(48000 * 12)
        func lift(_ f: Float) -> Float { level(out.l[t], at: f) - level(plain.l[t], at: f) }
        #expect(lift(63) - lift(2000) > 4.5)
        #expect(abs(lift(2000) - lift(1000)) < 1)
    }

    @Test func leftStaysLeft() {
        let g = noise(96000, seed: 14), silence = [Float](repeating: 0, count: 96000)
        let out = render(g, silence, immersive), tail = 48000..<96000
        #expect(db(rms(out.l[tail]) / rms(out.r[tail])) > 5)
    }

    @Test func turningTheHeadMovesTheSound() {
        let v = noise(96000, seed: 15), tail = 48000..<96000
        func ild(_ yaw: Float) -> Float {
            let out = render(v, v, immersive) { ssa_engine_set_head($0, yaw, 0, 0) }
            return db(rms(out.l[tail]) / rms(out.r[tail]))
        }
        #expect(abs(ild(0)) < 1.5)
        #expect(ild(60) > 3, "facing right, a singer in front is heard on the left")
        #expect(ild(-60) < -3)
    }

    @Test func outputNeverClips() {
        let l = noise(96000, seed: 16, gain: 3).map { max(-1, min(1, $0)) }
        for output in [SSA_OUTPUT_HEADPHONES, SSA_OUTPUT_BUILTIN_SPEAKERS, SSA_OUTPUT_EXTERNAL_SPEAKERS] {
            let out = render(l, l.reversed(), immersive, output: output)
            #expect(out.l.allSatisfy { $0.isFinite && abs($0) <= 0.985 })
            #expect(out.r.allSatisfy { $0.isFinite && abs($0) <= 0.985 })
        }
    }

    /// Dense and clipped to just below full scale, like a loud modern master.
    private func loudMaster(_ seconds: Int) -> ([Float], [Float]) {
        let n = 48000 * seconds, common = noise(n, seed: 30, gain: 0.9), a = noise(n, seed: 31, gain: 0.5), b = noise(n, seed: 32, gain: 0.5)
        return (zip(common, a).map { max(-0.98, min(0.98, $0 + $1)) }, zip(common, b).map { max(-0.98, min(0.98, $0 + $1)) })
    }

    @Test func loudMastersAreNotSquashed() {
        let (l, r) = loudMaster(16)
        let e = ssa_engine_create(48000, SSA_OUTPUT_HEADPHONES, nil)!
        defer { ssa_engine_destroy(e) }
        ssa_engine_set_params(e, immersive)
        var outL = [Float](repeating: 0, count: 480), outR = outL, reductions: [Float] = []
        for block in 0..<(l.count / 480) {
            l.withUnsafeBufferPointer { lp in r.withUnsafeBufferPointer { rp in
                ssa_engine_process(e, lp.baseAddress! + block * 480, rp.baseAddress! + block * 480, &outL, &outR, 480)
            } }
            let m = ssa_engine_read_meters(e)
            if block > 1000 { reductions.append(db(m.limiter)) }
        }
        let sorted = reductions.sorted(), typical = sorted[sorted.count / 2], headroom = db(ssa_engine_read_meters(e).headroom)
        print("LOUD rms \(db(rms(l[...]))) dB; limiter median \(typical), worst 1 % \(sorted[sorted.count / 100]) dB; headroom \(headroom) dB")
        #expect(typical > -1.2)
        #expect(sorted[sorted.count / 100] > -2.5)
        #expect(headroom >= -6.1)
    }

    @Test func silenceStaysSilent() {
        let out = render([Float](repeating: 0, count: 48000), [Float](repeating: 0, count: 48000), immersive)
        #expect(out.l.allSatisfy { abs($0) < 1e-6 })
        #expect(out.meters.levelMatch.isFinite)
    }

    @Test func fastEnoughForRealTime() {
        let l = noise(48000 * 10, seed: 17), r = noise(48000 * 10, seed: 18)
        let clock = ContinuousClock()
        let spent = clock.measure { _ = render(l, r, immersive) }
        let load: Double = spent / Duration.seconds(10)
        print("CPU load: \(String(format: "%.2f", load * 100)) % of one core")
        #expect(load < 0.15)
    }
}

// MARK: - Direct mode

@Suite struct DirectModeTests {
    private let direct: (OpaquePointer) -> Void = { ssa_engine_set_mode($0, SSA_MODE_DIRECT) }

    @Test func almostNoDelay() {
        let e = ssa_engine_create(48000, SSA_OUTPUT_HEADPHONES, nil)!
        defer { ssa_engine_destroy(e) }
        #expect(ssa_engine_latency(e) > 2048)
        ssa_engine_set_mode(e, SSA_MODE_DIRECT)
        #expect(Double(ssa_engine_latency(e)) / 48 < 6, "milliseconds")
    }

    @Test(arguments: [24000.0, 44100, 48000, 96000]) func loudnessMatchesTheOriginal(fs: Double) {
        let n = Int(fs * 8), common = noise(n, seed: 50), a = noise(n, seed: 51), b = noise(n, seed: 52)
        let l = zip(common, a).map { $0 + 0.5 * $1 }, r = zip(common, b).map { $0 + 0.5 * $1 }
        let out = render(l, r, neutral, fs: fs, configure: direct), from = Int(fs * 6)
        let change = db((rms(out.l[from...]) + rms(out.r[from...])) / (rms(l[from...]) + rms(r[from...])))
        #expect(abs(change) < 1.5, "level changed by \(change) dB")
        #expect(out.meters.renderErrors == 0)
    }

    @Test func originalIsAlignedInEveryMode() {
        let l = noise(48000, seed: 53), r = noise(48000, seed: 54)
        for mode in [SSA_MODE_BED, SSA_MODE_DIRECT, SSA_MODE_WIDE] {
            let out = render(l, r, neutral) { ssa_engine_set_mode($0, mode); ssa_engine_set_bypass($0, true) }
            let err = (10000..<48000).map { max(abs(out.l[$0] - l[$0 - out.latency]), abs(out.r[$0] - r[$0 - out.latency])) }.max()!
            #expect(db(err) < -80, "mode \(mode.rawValue): error \(db(err)) dB")
        }
    }

    @Test func turningTheHeadMovesTheSound() {
        let v = noise(96000, seed: 55), tail = 48000..<96000
        let out = render(v, v, neutral) { ssa_engine_set_mode($0, SSA_MODE_DIRECT); ssa_engine_set_head($0, 60, 0, 0) }
        #expect(db(rms(out.l[tail]) / rms(out.r[tail])) > 3)
    }

    @Test func neverClipsOnAnyOutput() {
        let l = noise(96000, seed: 56, gain: 3).map { max(-1, min(1, $0)) }
        for output in [SSA_OUTPUT_HEADPHONES, SSA_OUTPUT_BUILTIN_SPEAKERS, SSA_OUTPUT_EXTERNAL_SPEAKERS] {
            let out = render(l, l.reversed(), neutral, output: output, configure: direct)
            #expect(out.l.allSatisfy { $0.isFinite && abs($0) <= 0.985 } && out.r.allSatisfy { $0.isFinite && abs($0) <= 0.985 })
        }
    }

    /// Drives one engine block by block, as a device does.
    private func play(_ e: OpaquePointer, _ x: [Float]) -> [Float] {
        var out: [Float] = [], l = [Float](repeating: 0, count: 480), r = l
        for start in stride(from: 0, to: x.count - 479, by: 480) {
            x.withUnsafeBufferPointer { ssa_engine_process(e, $0.baseAddress! + start, $0.baseAddress! + start, &l, &r, 480) }
            out += l
        }
        return out
    }

    @Test func switchingModesFadesAndKeepsPlaying() {
        let e = ssa_engine_create(48000, SSA_OUTPUT_HEADPHONES, nil)!
        defer { ssa_engine_destroy(e) }
        ssa_engine_set_params(e, immersive)
        // A sine has no steps of its own, so a click would stand out.
        let sine = (0..<96000).map { 0.2 * sin(2 * Float.pi * 220 * Float($0) / 48000) }
        var steps: Float = 0
        for mode in [SSA_MODE_DIRECT, SSA_MODE_WIDE, SSA_MODE_BED, SSA_MODE_WIDE, SSA_MODE_DIRECT] {
            ssa_engine_set_mode(e, mode)
            let out = play(e, sine)
            #expect(rms(out[48000...]) > 0.05, "silent after switching to mode \(mode.rawValue)")
            steps = max(steps, zip(out[4800...], out[4801...]).map { abs($0 - $1) }.max()!)
        }
        #expect(steps < 0.03, "step of \(steps)")
        #expect(ssa_engine_read_meters(e).renderErrors == 0)
    }

    @Test func aNewModeStartsAtTheRightLoudness() {
        let e = ssa_engine_create(48000, SSA_OUTPUT_HEADPHONES, nil)!
        defer { ssa_engine_destroy(e) }
        var p = immersive
        p.surround = 1
        ssa_engine_set_params(e, p)
        let x = noise(96000, seed: 57)
        for mode in [SSA_MODE_BED, SSA_MODE_WIDE, SSA_MODE_DIRECT] {
            ssa_engine_set_mode(e, mode)
            // macOS loads the room in the background, which takes real time.
            for _ in 0..<60 { _ = play(e, [Float](repeating: 0, count: 480)); usleep(10_000) }
            let out = play(e, x)
            // From 0.2 s, after the fade, to 0.6 s: long before the measurement has settled.
            let early = db(rms(out[9600..<28800]) / rms(out[72000...]))
            #expect(abs(early) < 1.2, "mode \(mode.rawValue) starts \(early) dB off")
        }
    }

    @Test func applesRoomIsHeard() throws {
        let e = ssa_engine_create(48000, SSA_OUTPUT_HEADPHONES, nil)!
        defer { ssa_engine_destroy(e) }
        try #require(ssa_engine_has_apple_tuning(e))
        ssa_engine_set_params(e, neutral)
        ssa_engine_set_mode(e, SSA_MODE_DIRECT)
        // macOS loads the room in the background.
        for _ in 0..<100 { _ = play(e, [Float](repeating: 0, count: 480)); usleep(10_000) }
        var click = [Float](repeating: 0, count: 24000)
        click[480] = 0.5
        let out = play(e, click)
        let start = out.firstIndex { abs($0) > 0.01 } ?? 0
        let reflections = db(rms(out[(start + 480)..<(start + 3840)]) / rms(out[start..<(start + 240)]))
        #expect((-60 ... -15).contains(reflections), "reflections at \(reflections) dB")
        #expect(Double(start - 480) / 48 < 6)
    }
}

// MARK: - Wide mode

/// The expected values were measured on the stereo upmix of macOS 27.
@Suite struct WideModeTests {
    /// Shares of the input power above the crossover: left, right, centre, surrounds.
    private func shares(_ l: [Float], _ r: [Float]) -> [Float] {
        let u = ssa_upmixer_create(48000)!
        defer { ssa_upmixer_destroy(u) }
        ssa_upmixer_set_wide(u, true, 1)
        let bed = (0..<Int(SSA_BED_CHANNELS)).map { _ in UnsafeMutablePointer<Float>.allocate(capacity: l.count) }
        defer { bed.forEach { $0.deallocate() } }
        var p = neutral
        bed.map { $0 }.withUnsafeBufferPointer { ssa_upmixer_process(u, l, r, $0.baseAddress!, UInt32(l.count), &p) }
        func power(_ x: UnsafeBufferPointer<Float>) -> Float { // second-order high-pass at 500 Hz
            var a: Float = 0, b: Float = 0, sum: Float = 0
            for (i, v) in x.enumerated() {
                a += 0.0634 * (v - a)
                b += 0.0634 * (v - a - b)
                let y = v - a - b
                if i > 48000 { sum += y * y }
            }
            return sum
        }
        let total = l.withUnsafeBufferPointer(power) + r.withUnsafeBufferPointer(power)
        let out = bed.map { power(UnsafeBufferPointer(start: $0, count: l.count)) / total }
        for c in 6..<12 { #expect(out[c] == 0) }
        return [out[SSA_L], out[SSA_R], out[SSA_C], out[SSA_LS] + out[SSA_RS]]
    }

    @Test func soundsGoWhereMacOSPutsThem() {
        let n = 48000 * 5, v = noise(n, seed: 60), a = noise(n, seed: 61), b = noise(n, seed: 62)
        func mix(_ x: [Float], _ g: Float, _ y: [Float], _ h: Float) -> [Float] { zip(x, y).map { $0 * g + $1 * h } }
        let cases: [(String, [Float], [Float], [Float])] = [
            ("centred", v, v, [0, 0, 0.98, 0]),
            ("half panned", v, v.map { $0 / 2 }, [0.52, 0.13, 0.22, 0]),
            ("hard left", v, v.map { _ in 0 }, [1, 0, 0, 0]),
            ("half ambience", mix(v, 0.707, a, 0.707), mix(v, 0.707, b, 0.707), [0.23, 0.23, 0.31, 0.14]),
            ("ambience", a, b, [0.355, 0.355, 0.05, 0.24]),
        ]
        for (name, l, r, expected) in cases {
            let got = shares(l, r)
            for (g, e) in zip(got, expected) { #expect(abs(g - e) < 0.07, "\(name): \(got) instead of \(expected)") }
        }
    }

    @Test func oppositePhaseIsKept() {
        let v = noise(48000 * 4, seed: 63), got = shares(v, v.map { -$0 })
        #expect(got[0] + got[1] > 0.9 && got[2] < 0.01)
    }

    @Test(arguments: [24000.0, 44100, 48000, 96000]) func loudnessMatchesTheOriginal(fs: Double) {
        let n = Int(fs * 8), common = noise(n, seed: 64), a = noise(n, seed: 65), b = noise(n, seed: 66)
        let l = zip(common, a).map { $0 + 0.5 * $1 }, r = zip(common, b).map { $0 + 0.5 * $1 }
        var p = neutral
        p.surround = 1
        let out = render(l, r, p, fs: fs) { ssa_engine_set_mode($0, SSA_MODE_WIDE) }, from = Int(fs * 6)
        let change = db((rms(out.l[from...]) + rms(out.r[from...])) / (rms(l[from...]) + rms(r[from...])))
        #expect(abs(change) < 2.5, "level changed by \(change) dB")
        #expect(out.meters.renderErrors == 0)
        #expect(out.l.allSatisfy { $0.isFinite && abs($0) <= 0.985 })
    }
}

// MARK: - Device callback

@Suite struct CallbackTests {
    /// Runs the callback with a fake microphone stream in front of the tap stream.
    private func run(mic: Float, tap: [Float]?, split: Bool, muted: Bool = false) -> (l: Float, r: Float, meters: ssa_meters, silence: Double) {
        let e = ssa_engine_create(48000, SSA_OUTPUT_HEADPHONES, nil)!
        defer { ssa_engine_destroy(e) }
        ssa_engine_set_params(e, immersive)
        ssa_engine_set_muted(e, muted)
        let frames = 512
        let input = AudioBufferList.allocate(maximumBuffers: tap == nil ? 1 : 2)
        let output = AudioBufferList.allocate(maximumBuffers: split ? 2 : 1)
        defer { free(input.unsafeMutablePointer); free(output.unsafeMutablePointer) }
        var micData = [Float](repeating: mic, count: frames)
        var tapData = [Float](repeating: 0, count: frames * 2)
        var outA = [Float](repeating: 9, count: frames * 2), outB = outA
        var sumL: Float = 0, sumR: Float = 0
        var ts = AudioTimeStamp()
        for k in 0..<60 {
            if let tap { for i in 0..<(frames * 2) { tapData[i] = tap[k * frames * 2 + i] } }
            micData.withUnsafeMutableBytes { m in
                tapData.withUnsafeMutableBytes { t in
                    outA.withUnsafeMutableBytes { a in
                        outB.withUnsafeMutableBytes { b in
                            input[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(m.count), mData: tap == nil ? nil : m.baseAddress)
                            if tap != nil { input[1] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(t.count), mData: t.baseAddress) }
                            if split {
                                output[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: a.baseAddress)
                                output[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: b.baseAddress)
                            } else {
                                output[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(a.count), mData: a.baseAddress)
                            }
                            _ = ssa_engine_ioproc(0, &ts, input.unsafePointer, &ts, output.unsafeMutablePointer, &ts, UnsafeMutableRawPointer(e))
                        }
                    }
                }
            }
            guard k > 20 else { continue }
            for i in 0..<frames {
                sumL += abs(split ? outA[i] : outA[2 * i])
                sumR += abs(split ? outB[i] : outA[2 * i + 1])
            }
        }
        return (sumL, sumR, ssa_engine_read_meters(e), ssa_engine_silence(e))
    }

    private let left: [Float] = noise(60 * 512, seed: 20).flatMap { [$0, 0] }

    @Test(arguments: [false, true])
    func usesTheTapAndIgnoresTheMicrophone(split: Bool) {
        let quiet = run(mic: 0.5, tap: [Float](repeating: 0, count: 60 * 1024), split: split)
        #expect(quiet.l < 0.01, "microphone reached the output")
        #expect(!quiet.meters.heardSignal)
        let playing = run(mic: 0, tap: left, split: split)
        #expect(playing.l > 1.5 * playing.r)
        #expect(playing.meters.heardSignal)
    }

    @Test func missingInputGivesSilence() {
        let out = run(mic: 0, tap: nil, split: false)
        #expect(out.l == 0 || out.l < 0.01)
        #expect(!out.meters.heardSignal)
    }

    @Test func silenceIsMeasuredSinceTheLastSound() {
        let quiet = run(mic: 0, tap: [Float](repeating: 0, count: 60 * 1024), split: false)
        #expect(abs(quiet.silence - 60 * 512 / 48000) < 0.001)
        #expect(run(mic: 0, tap: left, split: false).silence == 0)
    }

    @Test func mutedEngineListensButStaysSilent() {
        let out = run(mic: 0, tap: left, split: false, muted: true)
        #expect(out.l == 0 && out.r == 0)
        #expect(out.meters.heardSignal)
    }
}
