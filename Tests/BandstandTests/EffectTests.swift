import AVFoundation
import BandstandCore
import BandstandDSP
import Foundation
import Testing

private func rms(_ x: ArraySlice<Float>) -> Double { (x.reduce(0.0) { $0 + Double($1 * $1) } / Double(x.count)).squareRoot() }
private func db(_ x: Double) -> Double { 20 * log10(max(x, 1e-12)) }

@Suite struct EffectTests {
    static let rooms = [BS_ROOM_STUDIO, BS_ROOM_LIVING, BS_ROOM_LARGE, BS_ROOM_HALL, BS_ROOM_CATHEDRAL]

    /// Seconds to fall 60 dB, from the slope of the tail after a noise burst.
    private func ringTime(_ rig: Rig, expecting decay: Double) -> Double {
        let fs = rig.fs
        var burst = [Float](repeating: 0, count: Int(fs * (0.4 + decay * 0.7)))
        var g = SystemRandomNumberGenerator()
        for i in 0..<Int(fs * 0.2) { burst[i] = Float.random(in: -0.3...0.3, using: &g) }
        let y = rig.run(l: burst).l
        #expect(y.allSatisfy { $0.isFinite && abs($0) < 2 })
        let w = Int(fs * decay * 0.12), a = Int(fs * (0.25 + decay * 0.1)), b = a + Int(fs * decay * 0.4)
        return 60 * decay * 0.4 / (db(rms(y[a..<(a + w)])) - db(rms(y[b..<(b + w)])))
    }

    /// Bigger rooms must ring longer, each must die away, and none may run off.
    @Test(arguments: [44100.0, 48000, 192000]) func roomsDecayAsDesigned(fs: Double) {
        var last = 0.0
        for room in Self.rooms {
            let rig = Rig(fs), decay = bs_room_decay(room)
            rig.set(room: room, mix: 1)
            let rt = ringTime(rig, expecting: decay)
            #expect(rt > last && rt > decay * 0.6 && rt < decay * 1.25, "room \(room.rawValue): \(rt) s, designed \(decay)")
            last = rt
        }
    }

    @Test(arguments: [0.5, 2.5, 8]) func reverbLengthIsHonoured(length: Double) {
        let rig = Rig()
        rig.set(reverb: 1, decay: length)
        let rt = ringTime(rig, expecting: length)
        #expect(rt > length * 0.35 && rt < length * 1.25, "asked for \(length) s, got \(rt)")
    }

    /// Reverb and Room are separate processors: each works alone, and together they are both heard.
    @Test func reverbAndRoomAreSeparateInTheEngine() {
        func tail(_ room: bs_room, _ reverb: Double) -> Double {  // level 1.5 s after a burst
            let rig = Rig()
            rig.set(room: room, mix: room == BS_ROOM_NONE ? 0 : 0.5, reverb: reverb, decay: 5)
            let y = rig.run(l: sine(700, 48000, 9600, amp: 0.3) + [Float](repeating: 0, count: 86400)).l
            return db(rms(y[72000..<76800]))
        }
        #expect(tail(BS_ROOM_NONE, 0) < -100)
        #expect(tail(BS_ROOM_STUDIO, 0) < -100)  // a small room is long gone
        #expect(tail(BS_ROOM_NONE, 0.5) > -60)  // the reverb needs no room to be heard
        #expect(tail(BS_ROOM_STUDIO, 0.5) > -60)
    }

    @Test func roomsAreSimilarlyLoudAndWide() {
        var g = SystemRandomNumberGenerator()
        let x = (0..<144_000).map { _ in Float.random(in: -0.2...0.2, using: &g) }
        for room in Self.rooms {
            let rig = Rig()
            rig.set(room: room, mix: 1)
            let y = rig.run(l: x)
            let change = db(rms(y.l[96000...])) - db(rms(x[96000...]))
            #expect(abs(change) < 4, "room \(room.rawValue) changes level by \(change) dB")
            #expect(zip(y.l, y.r).contains { abs($0 - $1) > 0.01 })
            #expect(abs(db(rms(y.l[48000...])) - db(rms(y.r[48000...]))) < 0.8, "room \(room.rawValue) leans to one side")
        }
    }

    /// A sound in the left channel must reach the right ear later and duller, as it does in the world.
    @Test(arguments: [44100.0, 48000, 96000]) func threeDFollowsHowEarsWork(fs: Double) {
        let rig = Rig(fs)
        rig.set(surround: 1)
        let n = Int(fs * 0.1)
        var click = [Float](repeating: 0, count: n)
        click[100] = 0.5
        let y = rig.run(l: click, r: [Float](repeating: 0, count: n))
        let direct = 0..<(100 + 95 * Int(fs / 48000) + Int(fs * 0.005))
        func arrival(_ x: [Float]) -> Int { direct.max { abs(x[$0]) < abs(x[$1]) }! }
        let gap = Double(arrival(y.r) - arrival(y.l)) / fs
        #expect(gap > 0.0004 && gap < 0.0008, "far ear is \(gap * 1000) ms late")
        #expect(y.l.map(abs).max()! > 3 * direct.map { abs(y.r[$0]) }.max()!)

        let silent = [Float](repeating: 0, count: Int(fs / 2))
        func farEar(_ f: Double) -> Double { level(rig.run(l: sine(f, fs, Int(fs / 2)), r: silent).r, f, fs) }
        let low = (0..<5).map { farEar(300 + 20 * Double($0)) }.reduce(0, +) / 5
        let high = (0..<5).map { farEar(8000 + 90 * Double($0)) }.reduce(0, +) / 5
        #expect(high < low - 2, "far ear: \(low) dB low, \(high) dB high")
    }

    /// Centred sound must open up between the ears without its tone or loudness being spoiled.
    @Test func threeDKeepsVoicesSolid() {
        let rig = Rig()
        rig.set(surround: 1)
        var g = SystemRandomNumberGenerator()
        let x = (0..<96000).map { _ in Float.random(in: -0.3...0.3, using: &g) }
        let y = rig.run(l: x)
        let l = y.l[24000...], r = y.r[24000...]
        let alike = zip(l, r).reduce(0.0) { $0 + Double($1.0 * $1.1) } / (rms(l) * rms(r) * Double(l.count))
        print("3D: ears \(alike) alike")
        #expect(alike > 0.6 && alike < 0.97, "ears \(alike) alike")
        #expect(abs(db(rms(l)) - db(rms(x[24000...]))) < 1.5)
        #expect(abs(db(rms(l)) - db(rms(r))) < 0.7, "leans to one side")
        #expect(abs(level(rig.run(l: sine(50, 48000, 48000)).l, 50, 48000)) < 2.5)  // bass stays put
    }

    /// The left ear's response of a room to one click, with the dry sound removed.
    private func roomClick(_ room: bs_room, _ fs: Double = 48000, seconds: Double = 2) -> [Double] {
        let rig = Rig(fs)
        rig.set(room: room, mix: 1)
        _ = rig.run(l: [Float](repeating: 0, count: Int(fs)))
        var x = [Float](repeating: 0, count: Int(fs * seconds))
        x[0] = 1
        var y = rig.run(l: x).l.map(Double.init)
        let d = Int(bs_engine_latency_frames(rig.e))
        y[d] -= 0.5
        return Array(y[d...])
    }

    /// The first rooms were silent for up to 85 ms, then echoed. A room must answer promptly and never pause.
    @Test(arguments: rooms) func roomsAnswerAtOnceWithoutAGap(room: bs_room) {
        let y = roomClick(room), top = y.map(abs).max()!
        let first = Double(y.firstIndex { abs($0) > top * 0.05 }!) / 48
        #expect(first >= 4.5 && first < 30, "first reflection after \(first) ms")
        func power(_ a: Double, _ b: Double) -> Double { db(rms(y[Int(a * 48)..<Int(b * 48)].map(Float.init)[...])) }
        let span = min(200, bs_room_decay(room) * 300)
        for start in stride(from: first, to: span, by: 12) {
            #expect(power(start, start + 25) > power(first, first + 25) - 32, "hole \(start) ms in")
        }
    }

    /// Smooth, not grainy: 100 ms in, echoes should be packed almost as densely as noise (1.0).
    @Test(arguments: rooms) func roomTailsAreDense(room: bs_room) {
        let y = roomClick(room), w = Int(0.02 * 48000), a = Int(0.11 * 48000), part = y[a..<(a + w)]
        let sd = (part.reduce(0) { $0 + $1 * $1 } / Double(w)).squareRoot()
        let density = Double(part.filter { abs($0) > sd }.count) / Double(w) / 0.3173
        #expect(density > 0.6, "density \(density)")
    }

    /// Treble used to be lost on every pass through the tail, which made big rooms muffled.
    @Test func bigRoomsKeepTheirTreble() {
        for (room, least) in [(BS_ROOM_LARGE, 0.45), (BS_ROOM_HALL, 0.8), (BS_ROOM_CATHEDRAL, 1.4)] {
            let band = Rig()  // the octave around 8 kHz
            band.set([Band(type: .bandPass, frequency: 8000, q: 1.4), Band(type: .bandPass, frequency: 8000, q: 1.4)])
            let y = band.run(l: roomClick(room, seconds: 3).map(Float.init)).l
            let gap = least * 0.4, a = Int(48000 * 0.12), b = a + Int(48000 * gap), w = 7200
            let rt = 60 * gap / (db(rms(y[a..<(a + w)])) - db(rms(y[b..<(b + w)])))
            #expect(rt > least && rt < bs_room_decay(room), "room \(room.rawValue): 8 kHz lasts \(rt) s")
        }
    }

    /// Third-octave tone of a centred sound: a room colours a little, but must not hollow it out.
    /// Measured with a click, because short bursts of noise vary by a few dB on their own.
    @Test(arguments: rooms) func roomsDoNotSpoilTheTone(room: bs_room) {
        var x = [Float](repeating: 0, count: 480_000)
        x[0] = 0.5
        let rig = Rig()
        rig.set(room: room, mix: 0.7)
        let y = rig.run(l: x).l
        func bandLevel(_ s: [Float], _ f: Double) -> Double {
            let b = Rig()
            b.set([Band(type: .bandPass, frequency: f, q: 4.3), Band(type: .bandPass, frequency: f, q: 4.3)])
            return db(rms(b.run(l: s).l[0...]))
        }
        for f in [125.0, 250, 500, 1000, 2000, 4000] {
            let change = bandLevel(y, f) - bandLevel(x, f)
            print("tone: room \(room.rawValue), \(f) Hz \(change)")
            #expect(abs(change) < 4.5, "\(f) Hz changes by \(change) dB")
        }
    }

    /// Mastered-loud music: kick, bass line, chords and hiss, peaking just below full scale.
    private func loudSong(_ peak: Float = 0.98) -> [Float] {
        var g = SystemRandomNumberGenerator()
        var x = (0..<168_000).map { i -> Float in
            let t = Double(i) / 48000, beat = t.truncatingRemainder(dividingBy: 0.5)
            let kick = 0.9 * exp(-beat * 9) * sin(2 * .pi * (52 * beat + 3 * (1 - exp(-beat * 40))))
            let line = 0.3 * sin(2 * .pi * 78 * t)
            let chord = [392.0, 494, 1000, 1480].map { 0.12 * sin(2 * .pi * $0 * t) }.reduce(0, +)
            return Float(kick + line + chord + Double.random(in: -0.08...0.08, using: &g))
        }
        let top = x.map(abs).max()!
        for i in x.indices { x[i] *= peak / top }
        return x
    }
    private func through(_ x: [Float], _ p: DeviceProfile, original: Bool = false) -> [Float] {
        let rig = Rig(), bands = p.eq.bands(sampleRate: 48000), raw = bands.map(\.dsp)
        var g = p.globals(preamp: p.preamp(for: bands, sampleRate: 48000), output: p.boost, original: original)
        bs_engine_set_params(rig.e, raw, Int32(raw.count), &g)
        bs_engine_reset(rig.e, 48000)
        return rig.run(l: x).l
    }
    private func band(_ s: [Float], _ f: Double, _ q: Double) -> Double {
        let b = Rig()
        b.set([Band(type: .bandPass, frequency: f, q: q), Band(type: .bandPass, frequency: f, q: q)])
        return db(rms(b.run(l: s).l[96000...]))
    }

    /// Bass at maximum used to come out as "everything else 12 dB quieter".
    @Test func moreBassMeansMoreBassNotLessVolume() {
        let x = loudSong()
        func profile(_ change: (inout DeviceProfile) -> Void) -> DeviceProfile { var p = DeviceProfile(); change(&p); return p }
        let graphic = profile { $0.eq.tenGains = [12, 12, 6, 0, 0, 0, 0, 0, 0, 0] }
        let cases: [(String, DeviceProfile)] = [
            ("simple slider at max", profile { $0.eq.mode = .simple; $0.eq.bass = 12 }),
            ("graphic sliders at max", graphic),
            ("bass effect 60%", profile { $0.stage.bassOn = true }),
            ("bass effect 100%", profile { $0.stage.bassOn = true; $0.stage.bassAmount = 1 }),
            ("both at max", profile { $0.eq.mode = .simple; $0.eq.bass = 12; $0.stage.bassOn = true; $0.stage.bassAmount = 1 }),
        ]
        let flat = through(x, DeviceProfile())
        for (name, p) in cases {
            let y = through(x, p)
            let bass = band(y, 62, 1) - band(flat, 62, 1), voice = band(y, 1000, 2) - band(flat, 1000, 2), all = db(rms(y[96000...])) - db(rms(flat[96000...]))
            print("bass: \(name): bass \(String(format: "%+.1f, voices %+.1f, overall %+.1f dB", bass, voice, all))")
            #expect(bass > 2.5 && voice > -3.5 && all > 1.5, "\(name)")
            #expect(y.allSatisfy { abs($0) <= 0.967 })
        }
    }

    /// With room to spare the boost is exact, and nothing above the bass changes.
    @Test func quietBassIsBoostedInFull() {
        for (f, want) in [(40.0, 11.4), (1000, 0), (8000, 0)] {
            let rig = Rig()
            rig.set(limiter: true, bass: 12)
            let x = sine(f, 48000, 96000, amp: 0.02), change = level(rig.run(l: x).l, f, 48000) - level(x, f, 48000)
            #expect(abs(change - want) < 0.8, "\(f) Hz changes by \(change)")
        }
        // Overtones exist only when the effect is on.
        for (bass, limit) in [(0.0, -110.0 ... -90.0), (12.0, -30.0 ... -8.0)] {
            let rig = Rig()
            rig.set(limiter: true, bass: bass)
            let y = rig.run(l: sine(50, 48000, 96000, amp: 0.05)).l
            let overtone = max(-105, level(y, 100, 48000) - level(y, 50, 48000))
            #expect(limit.contains(overtone), "bass \(bass): overtone \(overtone)")
        }
    }

    /// Loud bass that nobody boosted must pass untouched.
    @Test func bassGuardLeavesUnboostedMusicAlone() {
        let x = loudSong(0.95), y = through(x, DeviceProfile()), late = 95  // limiter look-ahead
        #expect(zip(x[48000..<160_000], y[(48000 + late)...]).allSatisfy { abs($0 - $1) < 1e-4 })
    }

    /// Dragging and switching the effect must not click.
    @Test func bassSwitchesWithoutClicks() {
        let rig = Rig()
        rig.set(limiter: true)
        let x = sine(60, 48000, 9600, amp: 0.2)
        var y: [Float] = []
        for bass in [0.0, 12, 5, 0, 12, 0] {
            rig.set(limiter: true, bass: bass, instantly: false)
            y += rig.run(l: x).l
        }
        let jump = zip(y, y.dropFirst()).map { abs($0 - $1) }.max()!
        #expect(jump < 0.02, "jump \(jump)")
    }

    @Test func noRoomLeavesSoundAlone() {
        let rig = Rig()
        rig.set(room: BS_ROOM_HALL, mix: 0)
        #expect(abs(level(rig.run(l: sine(1000, 48000, 48000)).l, 1000, 48000)) < 0.01)
    }

    @Test(arguments: [44100.0, 48000, 96000, 192000]) func liveSlowingLowersPitch(fs: Double) {
        for (f, s) in [(1000.0, 0.8), (110, 0.85), (440, 0.9)] {
            let rig = Rig(fs)
            rig.set(speed: s)
            let y = rig.run(l: sine(f, fs, Int(fs * 2))).l
            #expect(abs(level(y, f * s, fs)) < 1, "\(f) Hz at \(s): \(level(y, f * s, fs)) dB")
            #expect(level(y, f, fs) < -25)
        }
    }

    @Test func effectsSwitchWithoutClicksOrOverload() {
        let rig = Rig()
        rig.set(limiter: true)
        let x = sine(200, 48000, 24000)
        _ = rig.run(l: x)
        var y: [Float] = []
        for (room, mix, reverb, decay, speed, surround) in [
            (BS_ROOM_LARGE, 0.5, 0.0, 2.5, 1.0, 0.0), (BS_ROOM_LARGE, 0.5, 0.4, 2.5, 1, 1), (BS_ROOM_HALL, 0.5, 0.4, 6, 0.85, 0.5),
            (BS_ROOM_NONE, 0, 0.4, 1, 0.7, 0), (BS_ROOM_NONE, 0, 0, 1, 1, 1), (BS_ROOM_NONE, 0, 0, 1, 1, 0),
        ] {
            rig.set(limiter: true, room: room, mix: mix, reverb: reverb, decay: decay, surround: surround, speed: speed, instantly: false)
            y += rig.run(l: x).l
        }
        let step: Double = 2 * Double.pi * 200 / 48000
        let bend = sharpestBend(y)
        #expect(bend < 0.1 * step * step * 15, "sharpest bend \(bend)")
    }

    @Test func deckPlaysPausesAndSeeksThroughTheEQ() {
        let rig = Rig()
        rig.set([Band(frequency: 1000, gain: 6)], speed: 0.8)
        let tone = sine(1000, 48000, 48000).flatMap { [$0, $0] }, quiet = [Float](repeating: 0, count: 48000)
        #expect(bs_engine_deck_write(rig.e, tone, 48000) == 48000)
        bs_engine_deck_set_playing(rig.e, true)
        // Its reader already slowed it, so the deck itself must not be deepened again.
        #expect(abs(level(rig.run(l: quiet).l, 1000, 48000) - 6) < 0.1)
        #expect(bs_engine_deck_buffered(rig.e) == 0)

        _ = bs_engine_deck_write(rig.e, tone, 48000)
        bs_engine_deck_set_playing(rig.e, false)
        #expect(rms(rig.run(l: quiet).l[24000...]) < 1e-4)
        #expect(bs_engine_deck_buffered(rig.e) > 40000)
        bs_engine_deck_flush(rig.e)
        #expect(bs_engine_deck_buffered(rig.e) == 0)
    }
}

@Suite struct SongEffectTests {
    private func temp(_ name: String) -> URL { URL.temporaryDirectory.appending(path: "bandstand-\(UUID().uuidString)-\(name)") }

    private func makeSong(_ url: URL, rate: Double, channels: AVAudioChannelCount, seconds: Double) throws {
        let f = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: channels, AVLinearPCMBitDepthKey: 16])
        let n = Int(rate * seconds), b = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(n))!
        b.frameLength = AVAudioFrameCount(n)
        for c in 0..<Int(channels) { for i in 0..<n { b.floatChannelData![c][i] = Float(0.1 * sin(2 * .pi * 1000 * Double(i) / rate)) } }
        try f.write(from: b)
    }

    @Test(arguments: [(44100.0, AVAudioChannelCount(2), "wav"), (48000.0, 1, "m4a")])
    func savedSongIsReallySlower(rate: Double, channels: AVAudioChannelCount, ext: String) throws {
        let source = temp("in.wav"), target = temp("out." + ext)
        defer { [source, target].forEach { try? FileManager.default.removeItem(at: $0) } }
        try makeSong(source, rate: rate, channels: channels, seconds: 4)
        let before = try Data(contentsOf: source)
        var p = DeviceProfile()
        p.stage.slowedOn = true
        p.stage.speed = 0.8
        try SongRenderer.render(source, to: target, profile: p)

        let out = try SongReader(target)
        #expect(abs(out.duration - 5.05) < 0.1, "4 s at 80% should last about 5 s, got \(out.duration)")
        try out.configure(outputRate: 44100, speed: 1)
        var x: [Float] = []
        let n = try out.read(Int(44100 * 4.5), into: &x)
        let l = (0..<n).map { x[$0 * 2] }, r = (0..<n).map { x[$0 * 2 + 1] }
        #expect(abs(level(l, 800, 44100)) < 0.5 && abs(level(r, 800, 44100)) < 0.5)
        #expect(level(l, 1000, 44100) < -40)
        #expect(try Data(contentsOf: source) == before)
    }

    @Test func savedSongLetsTheRoomRingOut() throws {
        let source = temp("in.wav"), target = temp("out.wav")
        defer { [source, target].forEach { try? FileManager.default.removeItem(at: $0) } }
        try makeSong(source, rate: 44100, channels: 2, seconds: 2)
        var p = DeviceProfile()
        p.stage.slowedOn = true
        p.stage.reverbOn = true
        p.stage.reverbLength = 3
        try SongRenderer.render(source, to: target, profile: p)
        #expect(abs(try SongReader(target).duration - (2 / 0.85 + 3)) < 0.1)
        #expect(throws: SongError.self) { try SongRenderer.render(source, to: source, profile: p) }
        #expect(throws: SongError.self) { _ = try SongReader(URL(filePath: "/etc/hosts")) }
    }

    @Test func fiveEffectsAreIndependent() throws {
        for bits in 0..<32 {
            let (reverb, room, slowed, surround) = (bits & 1 != 0, bits & 2 != 0, bits & 4 != 0, bits & 8 != 0)
            var p = DeviceProfile()
            p.stage.reverbOn = reverb
            p.stage.roomOn = room
            p.stage.slowedOn = slowed
            p.stage.surroundOn = surround
            p.stage.bassOn = bits & 16 != 0
            let g = p.globals(preamp: 0, output: 0)
            #expect((g.reverb_mix > 0) == reverb)
            #expect((g.room_mix > 0 && g.room == BS_ROOM_LARGE) == room)
            #expect((g.speed < 1) == slowed)
            #expect((g.surround_mix > 0) == surround)
            #expect((g.bass_db > 0) == p.stage.bassOn)
            let o = p.globals(preamp: 0, output: 0, original: true)
            #expect(o.reverb_mix == 0 && o.room_mix == 0 && o.surround_mix == 0 && o.speed == 1 && o.bass_db == 0)
            #expect(try JSONDecoder().decode(Stage.self, from: JSONEncoder().encode(p.stage)) == p.stage)
        }
    }

    @Test func settingsFromEarlierEffectVersionsLoad() throws {
        func load(_ s: String) throws -> Stage { try JSONDecoder().decode(Stage.self, from: Data(s.utf8)) }
        let first = try load(#"{"room":4,"roomAmount":0.4,"speed":1}"#)
        #expect(first.roomOn && first.room == .hall && !first.reverbOn && !first.slowedOn)
        let second = try load(#"{"reverbOn":true,"room":3,"roomAmount":0.5,"slowedOn":false,"speed":0.8}"#)
        #expect(second.reverbOn && second.reverbAmount == 0.5 && !second.roomOn && !second.slowedOn && second.speed == 0.8)
    }

    @Test func settingsFromBeforeEffectsStillLoad() throws {
        let old = #"{"balance":0.5,"width":1.2,"crossfeed":0.3}"#
        let s = try JSONDecoder().decode(Stage.self, from: Data(old.utf8))
        #expect(s.balance == 0.5 && s.width == 1.2 && s.crossfeed == 0.3 && !s.reverbOn && !s.roomOn && !s.slowedOn && !s.surroundOn)
    }
}
