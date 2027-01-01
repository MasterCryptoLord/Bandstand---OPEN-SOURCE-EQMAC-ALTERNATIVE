import BandstandCore
import BandstandDSP
import Foundation
import Testing

final class Rig {
    let e: OpaquePointer
    let fs: Double
    init(_ fs: Double = 48000) {
        self.fs = fs
        e = bs_engine_create(fs)
    }
    deinit { bs_engine_destroy(e) }

    func set(_ bands: [Band] = [], eq: Bool = true, preamp: Double = 0, out: Double = 0, balance: Double = 0,
             width: Double = 1, cross: Double = 0, limiter: Bool = false, room: bs_room = BS_ROOM_NONE, mix: Double = 0,
             reverb: Double = 0, decay: Double = 2.5, surround: Double = 0, speed: Double = 1, bass: Double = 0, instantly: Bool = true) {
        var g = bs_globals(eq_enabled: eq, preamp_db: preamp, output_db: out, balance: balance, width: width,
                           crossfeed: cross, limiter: limiter, ceiling_db: -0.3, room: room, room_mix: mix, reverb_mix: reverb, reverb_decay: decay, surround_mix: surround, speed: speed, bass_db: bass)
        let b = bands.map(\.dsp)
        bs_engine_set_params(e, b, Int32(b.count), &g)
        if instantly {
            bs_engine_reset(e, fs)
            _ = run(l: [Float](repeating: 0, count: Int(fs / 5)))  // let the start-up fade finish
        }
    }

    func run(l: [Float], r: [Float]? = nil, chunk: Int = 512) -> (l: [Float], r: [Float]) {
        mix([(l, r ?? l)], chunk: chunk)
    }

    func mix(_ sources: [([Float], [Float])], chunk: Int = 512) -> (l: [Float], r: [Float]) {
        let n = sources[0].0.count
        var outL = [Float](repeating: 0, count: n), outR = outL
        let bufs = sources.map { s -> UnsafeMutablePointer<Float> in
            let p = UnsafeMutablePointer<Float>.allocate(capacity: n * 2)
            for i in 0..<n { p[i * 2] = s.0[i]; p[i * 2 + 1] = s.1[i] }
            return p
        }
        defer { bufs.forEach { $0.deallocate() } }
        let ch = [Int32](repeating: 2, count: sources.count)
        var at = 0
        while at < n {
            let c = min(chunk, n - at)
            let ptrs: [UnsafePointer<Float>?] = bufs.map { UnsafePointer($0 + at * 2) }
            outL.withUnsafeMutableBufferPointer { l in
                outR.withUnsafeMutableBufferPointer { r in
                    bs_engine_process(e, ptrs, ch, Int32(ptrs.count), l.baseAddress! + at, r.baseAddress! + at, Int32(c))
                }
            }
            at += c
        }
        return (outL, outR)
    }
}

func sine(_ f: Double, _ fs: Double, _ n: Int, amp: Double = 0.1) -> [Float] {
    (0..<n).map { Float(amp * sin(2 * .pi * f * Double($0) / fs)) }
}
/// The largest second difference, which a click makes jump. Written out plainly so older compilers can follow it.
func sharpestBend(_ y: [Float]) -> Double {
    var worst: Float = 0
    for i in 2..<y.count {
        let before: Float = y[i - 1] - y[i - 2]
        let after: Float = y[i] - y[i - 1]
        worst = max(worst, abs(after - before))
    }
    return Double(worst)
}

/// Level of one frequency in dB relative to `amp`, measured over the second half.
func level(_ x: [Float], _ f: Double, _ fs: Double, amp: Double = 0.1) -> Double {
    let half = x.count / 2
    var re = 0.0, im = 0.0, weight = 0.0
    for i in 0..<half {
        let w = 0.5 - 0.5 * cos(2 * .pi * Double(i) / Double(half))
        let p = 2 * .pi * f * Double(i + half) / fs
        re += w * Double(x[i + half]) * cos(p)
        im += w * Double(x[i + half]) * sin(p)
        weight += w
    }
    return 20 * log10(max(1e-9, 2 * (re * re + im * im).squareRoot() / weight / amp))
}

@Suite struct EngineTests {
    @Test func flatIsBitTransparentApartFromLatency() {
        let rig = Rig()
        rig.set(limiter: true)
        _ = rig.run(l: [Float](repeating: 0, count: 96000))
        var g = SystemRandomNumberGenerator()
        let x = (0..<8000).map { _ in Float.random(in: -0.5...0.5, using: &g) }
        let y = rig.run(l: x).l
        let d = Int(bs_engine_latency_frames(rig.e))
        let worst = (0..<(8000 - d)).map { abs(y[$0 + d] - x[$0]) }.max()!
        #expect(worst < 1e-5)
    }

    @Test(arguments: FilterType.allCases, [44100.0, 48000, 96000])
    func measuredResponseMatchesDrawnCurve(type: FilterType, fs: Double) {
        let band = Band(type: type, frequency: 1200, gain: 7, q: 1.3)
        let rig = Rig(fs)
        for f in [100.0, 700, 1300, 5000, 15000] {
            rig.set([band])
            let got = level(rig.run(l: sine(f, fs, Int(fs))).l, f, fs)
            let want = band.response(at: f, sampleRate: fs)
            #expect(abs(got - want) < 0.05, "\(type) at \(f): \(got) vs \(want)")
        }
    }

    @Test func bellHitsItsGainAtCentre() {
        #expect(abs(Band(frequency: 1000, gain: 9, q: 2).response(at: 1000, sampleRate: 48000) - 9) < 1e-6)
        #expect(abs(Band(type: .lowShelf, frequency: 1000, gain: -6, q: 0.7).response(at: 20, sampleRate: 48000) + 6) < 0.02)
        #expect(abs(Band(type: .highShelf, frequency: 1000, gain: 6, q: 0.7).response(at: 20000, sampleRate: 48000) - 6) < 0.05)
    }

    @Test func limiterNeverExceedsCeiling() {
        let rig = Rig()
        rig.set([Band(type: .lowShelf, frequency: 100, gain: 12)], out: 12, limiter: true)
        let ceiling = Float(pow(10.0, -0.3 / 20.0)) + 1e-6
        var g = SystemRandomNumberGenerator()
        let x = (0..<96000).map { i in
            (i / 4000) % 2 == 0 ? Float.random(in: -1...1, using: &g) : Float(sin(Double(i) * 0.01))
        }
        for chunk in [64, 512, 4096] {
            let y = rig.run(l: x, chunk: chunk)
            #expect((y.l + y.r).allSatisfy { abs($0) <= ceiling })
        }
        #expect(bs_engine_take_limiter_gain(rig.e) < 0.5)
    }

    @Test func changingBandsWhilePlayingDoesNotClick() {
        let rig = Rig()
        rig.set([])
        let x = sine(200, 48000, 48000)
        _ = rig.run(l: x)
        // A pure tone has a bounded second difference; a click would break it.
        let step: Double = 2 * Double.pi * 200 / 48000
        let quiet: Double = 0.1 * step * step
        rig.set([Band(frequency: 200, gain: 12), Band(type: .highShelf, frequency: 3000, gain: -12)], instantly: false)
        let y1 = rig.run(l: x).l
        rig.set([], instantly: false)
        let y2 = rig.run(l: x).l
        for y in [y1, y2] {
            let worst = sharpestBend(y)
            #expect(worst < quiet * 8, "second difference \(worst) vs \(quiet)")
        }
        #expect(abs(level(y1, 200, 48000) - 12) < 0.2)
        #expect(abs(level(y2, 200, 48000)) < 0.05)
    }

    @Test func perAppGainAndBypass() {
        let rig = Rig()
        rig.set([Band(frequency: 1000, gain: 6)])
        bs_engine_set_source(rig.e, 0, 1, false)
        bs_engine_set_source(rig.e, 1, 0.5, true)
        bs_engine_set_source(rig.e, 2, 0, false)
        let zero = [Float](repeating: 0, count: 48000), tone = sine(1000, 48000, 48000)
        #expect(abs(level(rig.mix([(tone, tone), (zero, zero), (zero, zero)]).l, 1000, 48000) - 6) < 0.05)
        #expect(abs(level(rig.mix([(zero, zero), (tone, tone), (zero, zero)]).l, 1000, 48000) + 6.02) < 0.05)
        #expect(level(rig.mix([(zero, zero), (zero, zero), (tone, tone)]).l, 1000, 48000) < -90)
    }

    @Test func stageControls() {
        let n = 48000, zero = [Float](repeating: 0, count: n), tone = sine(300, 48000, n)
        let rig = Rig()
        rig.set(balance: 1)
        #expect(level(rig.run(l: tone).l, 300, 48000) < -90)
        #expect(abs(level(rig.run(l: tone).r, 300, 48000)) < 0.05)
        rig.set(width: 0)
        #expect(abs(level(rig.run(l: tone, r: zero).r, 300, 48000) + 6.02) < 0.05)
        rig.set(cross: 1)
        #expect(level(rig.run(l: tone, r: zero).r, 300, 48000) > -12)
        #expect(abs(level(rig.run(l: tone).l, 300, 48000)) < 0.1)  // centred sound keeps its tone
    }

    @Test func masterFadeSilences() {
        let rig = Rig()
        rig.set()
        bs_engine_set_audible(rig.e, false)
        let y = rig.run(l: sine(500, 48000, 9600)).l
        #expect(y.suffix(1000).allSatisfy { abs($0) < 1e-6 })
    }

    /// Drives the real IO proc with the buffer layouts Core Audio can hand it.
    @Test func ioProcSkipsMicrophoneStreamsAndMapsChannels() {
        let rig = Rig()
        rig.set()
        let n = 512, abl = AudioBufferList.allocate(maximumBuffers: 2), out = AudioBufferList.allocate(maximumBuffers: 1)
        defer { free(abl.unsafeMutablePointer); free(out.unsafeMutablePointer) }
        let tap = UnsafeMutablePointer<Float>.allocate(capacity: n * 2)
        let o = UnsafeMutablePointer<Float>.allocate(capacity: n * 4)
        defer { tap.deallocate(); o.deallocate() }
        for i in 0..<n { tap[i * 2] = 0.25; tap[i * 2 + 1] = -0.5 }
        abl[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(n * 4), mData: nil)
        abl[1] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(n * 8), mData: tap)
        out[0] = AudioBuffer(mNumberChannels: 4, mDataByteSize: UInt32(n * 16), mData: o)
        bs_engine_configure_io(rig.e, 1, 1, 2, 3)
        var t = AudioTimeStamp()
        for _ in 0..<20 {
            #expect(bs_engine_io_proc(0, &t, abl.unsafePointer, &t, out.unsafeMutablePointer, &t, UnsafeMutableRawPointer(rig.e)) == 0)
        }
        let last = (n - 1) * 4
        #expect(o[last] == 0 && o[last + 1] == 0)
        #expect(abs(o[last + 2] - 0.25) < 1e-4 && abs(o[last + 3] + 0.5) < 1e-4)
    }

    @Test func fastEnoughForRealTime() {
        let rig = Rig()
        rig.set((0..<64).map { Band(frequency: 30 * pow(1.1, Double($0)), gain: 3) }, cross: 0.5, limiter: true)
        let x = sine(440, 48000, 480_000)
        let start = ContinuousClock.now
        _ = rig.run(l: x)
        let took = ContinuousClock.now - start
        print("64 bands, 10 s of audio in \(took)")
        #expect(took < .seconds(3))
    }
}
