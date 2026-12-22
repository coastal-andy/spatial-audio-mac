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

private let atrium = ssa_params(surround: 1, warmth: 0)
private let outputs = [SSA_OUTPUT_HEADPHONES, SSA_OUTPUT_BUILTIN_SPEAKERS, SSA_OUTPUT_EXTERNAL_SPEAKERS]

private func upmix(_ l: [Float], _ r: [Float], crossover: Bool = true, fs: Double = 48000, blocks: [Int] = [256]) -> [[Float]] {
    let u = ssa_upmixer_create(fs, crossover)!
    defer { ssa_upmixer_destroy(u) }
    let bed = (0..<Int(SSA_BED_CHANNELS)).map { _ in UnsafeMutablePointer<Float>.allocate(capacity: l.count) }
    defer { bed.forEach { $0.deallocate() } }
    var pos = 0, k = 0
    while pos < l.count {
        let n = min(blocks[k % blocks.count], l.count - pos)
        k += 1
        l.withUnsafeBufferPointer { lp in r.withUnsafeBufferPointer { rp in bed.map { $0 + pos }.withUnsafeBufferPointer {
            ssa_upmixer_process(u, lp.baseAddress! + pos, rp.baseAddress! + pos, $0.baseAddress!, UInt32(n), 1)
        } } }
        pos += n
    }
    return bed.map { Array(UnsafeBufferPointer(start: $0, count: l.count)) }
}

private func render(_ l: [Float], _ r: [Float], _ params: ssa_params = atrium, fs: Double = 48000,
                    output: ssa_output_type = SSA_OUTPUT_HEADPHONES,
                    configure: (OpaquePointer) -> Void = { _ in }) -> (l: [Float], r: [Float], latency: Int, meters: ssa_meters) {
    let e = ssa_engine_create(fs, output, nil)!
    defer { ssa_engine_destroy(e) }
    ssa_engine_set_params(e, params)
    configure(e)
    var outL = [Float](repeating: 0, count: l.count), outR = outL
    ssa_engine_process(e, l, r, &outL, &outR, UInt32(l.count))
    return (outL, outR, Int(ssa_engine_latency(e)), ssa_engine_read_meters(e))
}

/// Drives one engine block by block, as a device does.
private func play(_ e: OpaquePointer, _ l: [Float], _ r: [Float]? = nil, each: () -> Void = {}) -> [Float] {
    var out: [Float] = [], a = [Float](repeating: 0, count: 480), b = a
    let r = r ?? l
    for start in stride(from: 0, to: l.count - 479, by: 480) {
        l.withUnsafeBufferPointer { lp in r.withUnsafeBufferPointer { rp in
            ssa_engine_process(e, lp.baseAddress! + start, rp.baseAddress! + start, &a, &b, 480)
        } }
        out += a
        each()
    }
    return out
}

/// macOS loads the room in the background, which takes real time.
private func waitForRoom(_ e: OpaquePointer) {
    for _ in 0..<80 {
        _ = play(e, [Float](repeating: 0, count: 480))
        usleep(10_000)
    }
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

// MARK: - Upmixer

@Suite struct UpmixerTests {
    /// Shares of the input power above the crossover: left, right, centre, both surrounds.
    private func shares(_ l: [Float], _ r: [Float]) -> [Float] {
        func power(_ x: [Float]) -> Float { // second-order high-pass at 500 Hz
            var a: Float = 0, b: Float = 0, sum: Float = 0
            for (i, v) in x.enumerated() {
                a += 0.0634 * (v - a)
                b += 0.0634 * (v - a - b)
                let y = v - a - b
                if i > 48000 { sum += y * y }
            }
            return sum
        }
        let total = power(l) + power(r), bed = upmix(l, r).map { power($0) / total }
        return [bed[SSA_L], bed[SSA_R], bed[SSA_C], bed[SSA_LS] + bed[SSA_RS]]
    }

    /// The expected values were measured on the stereo upmix of macOS 27.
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

    @Test func blockSizeDoesNotChangeTheResult() {
        let l = noise(30000, seed: 3), r = noise(30000, seed: 4)
        let a = upmix(l, r), b = upmix(l, r, blocks: [1, 17, 511, 1024, 480, 3])
        for c in a.indices { #expect(a[c] == b[c], "channel \(c) differs") }
    }

    @Test func withoutCrossoverTheBassStaysInFront() {
        let bass = (0..<96000).map { 0.3 * sin(2 * Float.pi * 60 * Float($0) / 48000) }, tail = 48000..<96000
        let split = upmix(bass, bass), whole = upmix(bass, bass, crossover: false)
        #expect(rms(split[SSA_LFE][tail]) > 2 * rms(split[SSA_C][tail]))
        #expect(rms(whole[SSA_LFE][tail]) == 0)
        #expect(abs(db(rms(whole[SSA_C][tail]) / (rms(bass[tail]) * Float(2).squareRoot()))) < 1)
    }
}

// MARK: - Engine

@Suite struct EngineTests {
    @Test(arguments: [24000.0, 44100, 48000, 96000]) func loudnessMatchesTheOriginal(fs: Double) {
        let n = Int(fs * 8), common = noise(n, seed: 9), a = noise(n, seed: 10), b = noise(n, seed: 11)
        let l = zip(common, a).map { $0 + 0.5 * $1 }, r = zip(common, b).map { $0 + 0.5 * $1 }
        let out = render(l, r, fs: fs), from = Int(fs * 6)
        let change = db((rms(out.l[from...]) + rms(out.r[from...])) / (rms(l[from...]) + rms(r[from...])))
        #expect(abs(change) < 2.5, "level changed by \(change) dB")
        #expect(out.meters.renderErrors == 0)
    }

    @Test func startsAtTheRightLoudness() {
        let e = ssa_engine_create(48000, SSA_OUTPUT_HEADPHONES, nil)!
        defer { ssa_engine_destroy(e) }
        ssa_engine_set_params(e, atrium)
        waitForRoom(e)
        let out = play(e, noise(96000, seed: 57))
        // 0.2 s to 0.6 s, long before the measurement has settled, against the end.
        let early = db(rms(out[9600..<28800]) / rms(out[72000...]))
        #expect(abs(early) < 1.2, "starts \(early) dB off")
    }

    @Test func bypassIsTheOriginalSignal() {
        let l = noise(48000, seed: 12), r = noise(48000, seed: 13)
        let out = render(l, r) { ssa_engine_set_bypass($0, true) }
        // Skip the start: the fade-in and the switch to bypass happen there.
        let err = (10000..<48000).map { max(abs(out.l[$0] - l[$0 - out.latency]), abs(out.r[$0] - r[$0 - out.latency])) }.max()!
        #expect(db(err) < -80, "error \(db(err)) dB")
    }

    @Test func leftStaysLeft() {
        let g = noise(96000, seed: 14), out = render(g, [Float](repeating: 0, count: 96000)), tail = 48000..<96000
        #expect(db(rms(out.l[tail]) / rms(out.r[tail])) > 5)
    }

    @Test func turningTheHeadMovesTheSound() {
        let v = noise(96000, seed: 15), tail = 48000..<96000
        func ild(_ yaw: Float) -> Float {
            let out = render(v, v) { ssa_engine_set_head($0, yaw, 0, 0) }
            return db(rms(out.l[tail]) / rms(out.r[tail]))
        }
        #expect(abs(ild(0)) < 1.5)
        #expect(ild(60) > 3, "facing right, a singer in front is heard on the left")
        #expect(ild(-60) < -3)
    }

    @Test(arguments: outputs) func theLowsAreNotLost(output: ssa_output_type) {
        let (l, r) = song(10), out = render(l, r, output: output), t = 48000 * 5..<48000 * 10
        func change(_ f: Float) -> Float { level(out.l[t], at: f) + level(out.r[t], at: f) - level(l[t], at: f) - level(r[t], at: f) }
        let bass = (change(50) + change(70) + change(100)) / 6 - (change(500) + change(1000)) / 4
        print("BASS output \(output.rawValue): \(bass) dB against the mids")
        #expect((-2.0 ... 6).contains(bass), "\(bass) dB")
    }

    @Test func warmthLiftsOnlyTheLows() {
        let (l, r) = song(10), t = 48000 * 5..<48000 * 10
        let plain = render(l, r), out = render(l, r, ssa_params(surround: 1, warmth: 6))
        func lift(_ f: Float) -> Float { level(out.l[t], at: f) - level(plain.l[t], at: f) }
        #expect(lift(63) - lift(2000) > 3.5)
        #expect(abs(lift(2000) - lift(1000)) < 1)
    }

    @Test(arguments: outputs) func outputNeverClips(output: ssa_output_type) {
        let l = noise(96000, seed: 16, gain: 3).map { max(-1, min(1, $0)) }
        let out = render(l, l.reversed(), output: output)
        #expect(out.l.allSatisfy { $0.isFinite && abs($0) <= 0.985 } && out.r.allSatisfy { $0.isFinite && abs($0) <= 0.985 })
    }

    @Test func loudMastersAreNotSquashed() {
        // Dense and clipped to just below full scale, like a loud modern master.
        let n = 48000 * 16, common = noise(n, seed: 30, gain: 0.9), a = noise(n, seed: 31, gain: 0.5), b = noise(n, seed: 32, gain: 0.5)
        let l = zip(common, a).map { max(-0.98, min(0.98, $0 + $1)) }, r = zip(common, b).map { max(-0.98, min(0.98, $0 + $1)) }
        let e = ssa_engine_create(48000, SSA_OUTPUT_HEADPHONES, nil)!
        defer { ssa_engine_destroy(e) }
        ssa_engine_set_params(e, atrium)
        var reductions: [Float] = [], headroom: Float = 1
        _ = play(e, l, r) {
            let m = ssa_engine_read_meters(e)
            reductions.append(db(m.limiter))
            headroom = m.headroom
        }
        let settled = reductions.dropFirst(1000).sorted(), typical = settled[settled.count / 2], worst = settled[settled.count / 100]
        print("LOUD limiter median \(typical), worst 1 % \(worst) dB; headroom \(db(headroom)) dB")
        #expect(typical > -1.2)
        #expect(worst > -2.5)
        #expect(db(headroom) >= -6.1)
    }

    @Test func applesRoomIsHeard() throws {
        let e = ssa_engine_create(48000, SSA_OUTPUT_HEADPHONES, nil)!
        defer { ssa_engine_destroy(e) }
        try #require(ssa_engine_has_apple_tuning(e))
        ssa_engine_set_params(e, atrium)
        waitForRoom(e)
        var click = [Float](repeating: 0, count: 24000)
        click[480] = 0.5
        let out = play(e, click), start = 480 + Int(ssa_engine_latency(e))
        let reflections = db(rms(out[(start + 480)..<(start + 3840)]) / rms(out[(start - 120)..<(start + 240)]))
        #expect((-60 ... -15).contains(reflections), "reflections at \(reflections) dB")
    }

    @Test func silenceStaysSilent() {
        let out = render([Float](repeating: 0, count: 48000), [Float](repeating: 0, count: 48000))
        #expect(out.l.allSatisfy { abs($0) < 1e-6 })
        #expect(out.meters.levelMatch.isFinite)
    }

    @Test func fastEnoughForRealTime() {
        let l = noise(48000 * 10, seed: 17), r = noise(48000 * 10, seed: 18)
        let load: Double = ContinuousClock().measure { _ = render(l, r) } / Duration.seconds(10)
        print("CPU load: \(String(format: "%.2f", load * 100)) % of one core")
        #expect(load < 0.15)
    }
}

// MARK: - Device callback

@Suite struct CallbackTests {
    /// Runs the callback with a fake microphone stream in front of the tap stream.
    private func run(mic: Float, tap: [Float]?, split: Bool, muted: Bool = false) -> (l: Float, r: Float, meters: ssa_meters, silence: Double) {
        let e = ssa_engine_create(48000, SSA_OUTPUT_HEADPHONES, nil)!
        defer { ssa_engine_destroy(e) }
        ssa_engine_set_params(e, atrium)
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
