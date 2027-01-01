import BandstandDSP
import Foundation

public enum FilterType: String, Codable, CaseIterable, Identifiable, Sendable {
    case bell, lowShelf, highShelf, lowPass, highPass, notch, bandPass
    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .bell: "Bell"
        case .lowShelf: "Low shelf"
        case .highShelf: "High shelf"
        case .lowPass: "Low pass"
        case .highPass: "High pass"
        case .notch: "Notch"
        case .bandPass: "Band pass"
        }
    }

    public var hasGain: Bool { self == .bell || self == .lowShelf || self == .highShelf }

    var dsp: bs_filter_type {
        switch self {
        case .bell: BS_BELL
        case .lowShelf: BS_LOW_SHELF
        case .highShelf: BS_HIGH_SHELF
        case .lowPass: BS_LOW_PASS
        case .highPass: BS_HIGH_PASS
        case .notch: BS_NOTCH
        case .bandPass: BS_BAND_PASS
        }
    }
}

public struct Band: Codable, Hashable, Identifiable, Sendable {
    public static let frequencyRange = 20.0...20_000.0
    public static let gainRange = -24.0...24.0
    public static let qRange = 0.1...18.0

    public var id: UUID
    public var type: FilterType
    public var frequency: Double
    public var gain: Double
    public var q: Double
    public var enabled: Bool

    public init(id: UUID = UUID(), type: FilterType = .bell, frequency: Double, gain: Double = 0, q: Double = 1, enabled: Bool = true) {
        self.id = id
        self.type = type
        self.frequency = frequency
        self.gain = gain
        self.q = q
        self.enabled = enabled
    }

    public var dsp: bs_band {
        bs_band(type: type.dsp, enabled: enabled, freq: frequency, gain_db: type.hasGain ? gain : 0, q: q)
    }

    public func response(at freq: Double, sampleRate: Double) -> Double {
        var b = dsp
        return bs_band_response_db(&b, sampleRate, freq)
    }
}

public enum EQMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case simple, graphic, parametric
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .simple: "Simple"
        case .graphic: "Graphic"
        case .parametric: "Parametric"
        }
    }
}

public enum GraphicLayout: Int, Codable, CaseIterable, Identifiable, Sendable {
    case ten = 10, thirtyOne = 31
    public var id: Int { rawValue }

    public var frequencies: [Double] {
        switch self {
        case .ten: [31.5, 63, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
        case .thirtyOne:
            [20, 25, 31.5, 40, 50, 63, 80, 100, 125, 160, 200, 250, 315, 400, 500, 630, 800, 1000, 1250, 1600, 2000,
             2500, 3150, 4000, 5000, 6300, 8000, 10000, 12500, 16000, 20000]
        }
    }
    public var q: Double { self == .ten ? 1.41 : 4.32 }
}

public struct EQSettings: Codable, Hashable, Sendable {
    public static let sliderRange = -12.0...12.0

    public var mode: EQMode = .graphic
    public var bass = 0.0
    public var mid = 0.0
    public var treble = 0.0
    public var layout: GraphicLayout = .ten
    public var tenGains = [Double](repeating: 0, count: 10)
    public var thirtyOneGains = [Double](repeating: 0, count: 31)
    public var parametric: [Band] = []
    /// Makes room for boosts without being asked. See `DeviceProfile.preamp`.
    public var autoHeadroom = true
    public var manualPreamp = 0.0

    public init() {}

    public init(tenGains: [Double]) {
        self.tenGains = tenGains
    }

    public init(parametric: [Band], preamp: Double? = nil) {
        mode = .parametric
        self.parametric = parametric
        if let preamp {
            autoHeadroom = false
            manualPreamp = preamp
        }
    }

    public var graphicGains: [Double] {
        get { layout == .ten ? tenGains : thirtyOneGains }
        set { if layout == .ten { tenGains = newValue } else { thirtyOneGains = newValue } }
    }

    /// The filters that realise these settings at a given sample rate.
    public func bands(sampleRate: Double) -> [Band] {
        switch mode {
        case .simple:
            return [
                Band(type: .lowShelf, frequency: 150, gain: bass, q: 0.71),
                Band(type: .bell, frequency: 1000, gain: mid, q: 0.6),
                Band(type: .highShelf, frequency: 5000, gain: treble, q: 0.71),
            ]
        case .graphic:
            let usable = layout.frequencies.indices.filter { layout.frequencies[$0] < sampleRate * 0.46 }
            return GraphicSolver.bands(
                frequencies: usable.map { layout.frequencies[$0] }, targets: usable.map { graphicGains[$0] },
                q: layout.q, sampleRate: sampleRate)
        case .parametric:
            return Array(parametric.prefix(Int(BS_MAX_BANDS)))
        }
    }

    /// The gain now set for the deepest notes.
    var deepest: Double {
        switch mode {
        case .simple: bass
        case .graphic: zip(layout.frequencies, graphicGains).filter { (30...80).contains($0.0) }.map(\.1).max() ?? 0
        case .parametric: Response.curve(of: parametric, at: [40, 60], sampleRate: 48000).max() ?? 0
        }
    }

    public var isFlat: Bool {
        switch mode {
        case .simple: bass == 0 && mid == 0 && treble == 0
        case .graphic: graphicGains.allSatisfy { $0 == 0 }
        case .parametric: parametric.allSatisfy { !$0.enabled || ($0.type.hasGain && $0.gain == 0) }
        }
    }

    public func preamp(for bands: [Band], sampleRate: Double) -> Double {
        autoHeadroom ? -Response.peak(of: bands, sampleRate: sampleRate) : manualPreamp
    }

    /// With the clip guard on, turning everything down by the largest boost would only make a boost sound like
    /// a cut everywhere else. The engine holds loud bass by itself, so only big boosts higher up need some room.
    public func guardedPreamp(for bands: [Band], sampleRate: Double) -> Double {
        guard autoHeadroom else { return manualPreamp }
        let above = Response.axis(400).filter { $0 >= 250 }
        return -max(0, (Response.curve(of: bands, at: above, sampleRate: sampleRate).max() ?? 0) - 6)
    }
}

/// The bass end of an EQ as the listener set it, kept while the Bass effect is moving those controls.
public struct LowEnd: Codable, Hashable, Sendable {
    var bass: Double, ten: [Double], thirtyOne: [Double]
    static let bandID = UUID(uuidString: "BA550000-0000-4000-8000-000000000000")!

    init(_ eq: EQSettings) { (bass, ten, thirtyOne) = (eq.bass, eq.tenGains, eq.thirtyOneGains) }

    /// 1 for the deepest sliders, easing to 0 by 200 Hz so the curve has no cliff.
    static func share(_ f: Double) -> Double { f <= 80 ? 1 : max(0, 1 - log2(f / 80) / 1.3) }

    private func held(_ own: [Double], _ layout: GraphicLayout, at db: Double) -> [Double] {
        zip(own, layout.frequencies).map { $0 + (db - $0) * Self.share($1) }
    }

    func hold(_ eq: inout EQSettings, at db: Double) {
        eq.bass = db
        for (i, f) in GraphicLayout.ten.frequencies.enumerated() where Self.share(f) > 0 { eq.tenGains[i] = held(ten, .ten, at: db)[i] }
        for (i, f) in GraphicLayout.thirtyOne.frequencies.enumerated() where Self.share(f) > 0 { eq.thirtyOneGains[i] = held(thirtyOne, .thirtyOne, at: db)[i] }
        if let i = eq.parametric.firstIndex(where: { $0.id == Self.bandID }) {
            eq.parametric[i].gain = db
        } else {
            var band = Band(type: .lowShelf, frequency: 100, gain: db, q: 0.7)
            band.id = Self.bandID
            eq.parametric.insert(band, at: 0)
        }
    }

    /// Puts the listener's own values back, except where they have since moved a control by hand.
    func release(_ eq: inout EQSettings, from db: Double) {
        func same(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 1e-6 }
        if same(eq.bass, db) { eq.bass = bass }
        let a = held(ten, .ten, at: db), b = held(thirtyOne, .thirtyOne, at: db)
        for (i, f) in GraphicLayout.ten.frequencies.enumerated() where Self.share(f) > 0 && same(eq.tenGains[i], a[i]) { eq.tenGains[i] = ten[i] }
        for (i, f) in GraphicLayout.thirtyOne.frequencies.enumerated() where Self.share(f) > 0 && same(eq.thirtyOneGains[i], b[i]) { eq.thirtyOneGains[i] = thirtyOne[i] }
        eq.parametric.removeAll { $0.id == Self.bandID }
    }
}

public enum Response {
    /// Log-spaced frequencies from 20 Hz to 20 kHz.
    public static func axis(_ count: Int) -> [Double] {
        (0..<count).map { 20 * pow(1000, Double($0) / Double(count - 1)) }
    }

    public static func curve(of bands: [Band], at freqs: [Double], sampleRate: Double) -> [Double] {
        var total = [Double](repeating: 0, count: freqs.count)
        for band in bands where band.enabled {
            var b = band.dsp
            for i in freqs.indices { total[i] += bs_band_response_db(&b, sampleRate, freqs[i]) }
        }
        return total
    }

    /// Highest boost anywhere in the audible range, never below zero.
    public static func peak(of bands: [Band], sampleRate: Double) -> Double {
        let freqs = axis(400) + bands.map(\.frequency)
        return max(0, curve(of: bands, at: freqs, sampleRate: sampleRate).max() ?? 0)
    }
}

/// Neighbouring graphic-EQ bands overlap, so naively a slider at +6 dB can yield +9 dB. This solves for
/// the filter gains that make the real curve pass through every slider.
public enum GraphicSolver {
    public static func bands(frequencies: [Double], targets: [Double], q: Double, sampleRate: Double) -> [Band] {
        let n = frequencies.count
        var bands = frequencies.map { Band(frequency: $0, gain: 0, q: q) }
        guard targets.contains(where: { $0 != 0 }) else { return bands }

        // How much band j moves the curve at centre i, per dB.
        let probe = 6.0
        var matrix = [[Double]](repeating: [Double](repeating: 0, count: n), count: n)
        for j in 0..<n {
            let b = Band(frequency: frequencies[j], gain: probe, q: q)
            for i in 0..<n { matrix[i][j] = b.response(at: frequencies[i], sampleRate: sampleRate) / probe }
        }
        for _ in 0..<6 {
            let now = Response.curve(of: bands, at: frequencies, sampleRate: sampleRate)
            let error = zip(targets, now).map { $0 - $1 }
            if error.allSatisfy({ abs($0) < 0.01 }) { break }
            let fix = solve(matrix, error)
            for i in 0..<n { bands[i].gain = min(30, max(-30, bands[i].gain + fix[i])) }
        }
        return bands
    }

    static func solve(_ a: [[Double]], _ b: [Double]) -> [Double] {
        var a = a, b = b
        let n = b.count
        for c in 0..<n {
            let p = (c..<n).max { abs(a[$0][c]) < abs(a[$1][c]) }!
            a.swapAt(c, p)
            b.swapAt(c, p)
            guard abs(a[c][c]) > 1e-9 else { continue }
            for r in (c + 1)..<max(n, c + 1) {
                let f = a[r][c] / a[c][c]
                if f == 0 { continue }
                for k in c..<n { a[r][k] -= f * a[c][k] }
                b[r] -= f * b[c]
            }
        }
        var x = [Double](repeating: 0, count: n)
        for r in stride(from: n - 1, through: 0, by: -1) {
            guard abs(a[r][r]) > 1e-9 else { continue }
            x[r] = (b[r] - ((r + 1)..<max(n, r + 1)).reduce(0) { $0 + a[r][$1] * x[$1] }) / a[r][r]
        }
        return x
    }
}

public enum Room: Int, Codable, CaseIterable, Identifiable, Sendable {
    case none, studio, living, large, hall, cathedral
    public var id: Int { rawValue }
    public var title: String {
        switch self {
        case .none: "None"
        case .studio: "Studio"
        case .living: "Living room"
        case .large: "Large room"
        case .hall: "Concert hall"
        case .cathedral: "Cathedral"
        }
    }
    public static let choices = allCases.filter { $0 != .none }
    public var dsp: bs_room { bs_room(rawValue: Int32(rawValue)) ?? BS_ROOM_NONE }
    /// Seconds until the sound has died away.
    public var decay: Double { bs_room_decay(dsp) }
}

/// Where the sound happens, separate from its tone.
public struct Stage: Codable, Hashable, Sendable {
    public static let speedRange = 0.6...0.98
    public static let lengthRange = 0.5...8.0

    public var balance = 0.0
    public var width = 1.0
    public var crossfeed = 0.0
    /// Five independent effects. Switching one off keeps its settings for next time.
    public var reverbOn = false
    public var reverbAmount = 0.35
    public var reverbLength = 2.5  // seconds
    public var roomOn = false
    public var room = Room.large
    public var roomAmount = 0.35
    public var slowedOn = false
    public var speed = 0.85
    public var surroundOn = false  // shown as "3D"
    public var surroundAmount = 0.7
    public var bassOn = false
    public var bassAmount = 0.6
    public init() {}

    /// Settings saved by an earlier version lack the newer fields; keep the rest.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Stage()
        func number(_ key: CodingKeys, _ fallback: Double) throws -> Double { try c.decodeIfPresent(Double.self, forKey: key) ?? fallback }
        balance = try number(.balance, d.balance)
        width = try number(.width, d.width)
        crossfeed = try number(.crossfeed, d.crossfeed)
        roomAmount = try number(.roomAmount, d.roomAmount)
        reverbAmount = try number(.reverbAmount, roomAmount)
        reverbLength = try number(.reverbLength, d.reverbLength).clamped(to: Self.lengthRange)
        surroundOn = try c.decodeIfPresent(Bool.self, forKey: .surroundOn) ?? d.surroundOn
        surroundAmount = try number(.surroundAmount, d.surroundAmount)
        bassOn = try c.decodeIfPresent(Bool.self, forKey: .bassOn) ?? d.bassOn
        bassAmount = try number(.bassAmount, d.bassAmount)
        // Before the switches existed, "no room" and 100% speed meant off.
        let savedRoom = (try? c.decodeIfPresent(Room.self, forKey: .room)) ?? Room.none
        let savedSpeed = try number(.speed, 1)
        let savedReverb = try c.decodeIfPresent(Bool.self, forKey: .reverbOn)
        reverbOn = savedReverb ?? false
        roomOn = try c.decodeIfPresent(Bool.self, forKey: .roomOn) ?? (savedReverb == nil && savedRoom != .none)
        slowedOn = try c.decodeIfPresent(Bool.self, forKey: .slowedOn) ?? (savedSpeed < 0.995)
        room = savedRoom == .none ? d.room : savedRoom
        speed = savedSpeed < 0.995 ? savedSpeed.clamped(to: Self.speedRange) : d.speed
    }

    /// What is actually heard, switches included.
    public var activeReverb: Double { reverbOn ? reverbAmount : 0 }
    public var activeRoom: Room { roomOn && roomAmount > 0 ? room : .none }
    public var activeSurround: Double { surroundOn ? surroundAmount : 0 }
    /// Decibels added to the deepest notes.
    public var activeBass: Double { bassOn ? bassAmount.clamped(to: 0...1) * 12 : 0 }
    public var activeSpeed: Double { slowedOn ? speed : 1 }
    /// Seconds of sound left after the music stops.
    public var ringOut: Double { activeRoom.decay + (activeReverb > 0 ? reverbLength : 0) }
}

public struct DeviceProfile: Codable, Hashable, Sendable {
    public var eq = EQSettings()
    public var presetName: String? = "Flat"
    public var stage = Stage()
    public var boost = 0.0
    /// Used only where the hardware has no volume control, such as HDMI displays.
    public var softwareVolume = 1.0
    public var clipGuard = true
    /// The listener's own bass settings while the Bass effect is on.
    public private(set) var ownLowEnd: LowEnd?
    public init() {}

    /// The Bass effect drives the EQ's bass: 100% is +12 dB. Call after any change, with the profile as it was.
    public mutating func followBass(after old: DeviceProfile) {
        guard stage.bassOn != old.stage.bassOn || stage.bassAmount != old.stage.bassAmount else { return }
        if stage.bassOn {
            holdBass()
        } else {
            ownLowEnd?.release(&eq, from: old.stage.activeBass)
            ownLowEnd = nil
        }
    }

    /// `replaced` means the whole EQ is new, from a preset for example, so its bass is what to return to later.
    public mutating func holdBass(replaced: Bool = false) {
        guard stage.bassOn else { return }
        if ownLowEnd == nil || replaced {
            // Switching on must never lower the bass, so start from the listener's own level if that is higher.
            if ownLowEnd == nil { stage.bassAmount = max(stage.bassAmount, min(1, eq.deepest / 12)) }
            ownLowEnd = LowEnd(eq)
        }
        ownLowEnd?.hold(&eq, at: stage.activeBass)
    }

    /// The EQ without the Bass effect's hand on it.
    public var ownEQ: EQSettings {
        var own = eq
        ownLowEnd?.release(&own, from: stage.activeBass)
        return own
    }

    /// How far the signal is turned down (or up) before the EQ.
    public func preamp(for bands: [Band], sampleRate: Double) -> Double {
        if clipGuard || !eq.autoHeadroom { return eq.guardedPreamp(for: bands, sampleRate: sampleRate) }
        return eq.preamp(for: bands + [Band(type: .lowShelf, frequency: 100, gain: stage.activeBass, q: 0.7)], sampleRate: sampleRate)
    }

    /// `original` lifts out the EQ and the effects so the two can be compared.
    public func globals(preamp: Double, output: Double, original: Bool = false) -> bs_globals {
        bs_globals(
            eq_enabled: !original, preamp_db: preamp, output_db: output, balance: stage.balance, width: stage.width,
            crossfeed: stage.crossfeed, limiter: clipGuard, ceiling_db: -0.3, room: stage.activeRoom.dsp,
            room_mix: original || stage.activeRoom == .none ? 0 : stage.roomAmount,
            reverb_mix: original ? 0 : stage.activeReverb, reverb_decay: stage.reverbLength,
            surround_mix: original ? 0 : stage.activeSurround, speed: original ? 1 : stage.activeSpeed,
            bass_db: original ? 0 : stage.activeBass)
    }
}

public struct AppMix: Codable, Hashable, Sendable {
    public var volume = 1.0
    public var muted = false
    public var bypassEQ = false
    public init() {}
    public var isDefault: Bool { self == AppMix() }
    public var gain: Double { muted ? 0 : volume }
}

public struct Preset: Codable, Hashable, Identifiable, Sendable {
    public var name: String
    public var eq: EQSettings
    public var id: String { name }
    public init(name: String, eq: EQSettings) {
        self.name = name
        self.eq = eq
    }

    public static let builtIn: [Preset] = [
        .init(name: "Flat", eq: .init()),
        .init(name: "Warm bass", eq: .init(tenGains: [5, 4.5, 3, 1.5, 0, 0, 0, 0, 0, 0])),
        .init(name: "Sub weight", eq: .init(tenGains: [7, 4, 0.5, -1.5, -0.5, 0, 0, 0, 0, 0])),
        .init(name: "Air", eq: .init(tenGains: [0, 0, 0, 0, 0, 0, 0.5, 1.5, 3, 5])),
        .init(name: "Voices forward", eq: .init(tenGains: [-5, -4, -2, -1, 0.5, 2.5, 3.5, 2.5, 0, -1])),
        .init(name: "Late night", eq: .init(tenGains: [-7, -5, -2.5, 0, 1, 1.5, 1.5, 0.5, -1.5, -3])),
        .init(name: "Laptop speakers", eq: .init(tenGains: [-9, -3, 3, 2, -1, -1, 0.5, 1.5, 2, 1])),
        .init(name: "Electronic", eq: .init(tenGains: [5.5, 4, 1, -1, -2, -0.5, 1, 2, 3, 3.5])),
        .init(name: "Guitars", eq: .init(tenGains: [2, 3, 1.5, 0, -1.5, -0.5, 1.5, 3, 2.5, 1.5])),
        .init(name: "Strings and piano", eq: .init(tenGains: [1, 1, 0.5, 0, 0, -0.5, -0.5, 0.5, 1.5, 2])),
        .init(name: "Soften harshness", eq: .init(tenGains: [0, 0, 0.5, 0.5, 0, 0, -1.5, -3.5, -2.5, -1])),
    ]
}

/// Everything remembered between launches.
public struct SavedState: Codable, Sendable {
    public var enabled = true
    public var profiles: [String: DeviceProfile] = [:]
    public var apps: [String: AppMix] = [:]
    public var presets: [Preset] = []
    public var showSpectrum = true
    public init() {}
}
