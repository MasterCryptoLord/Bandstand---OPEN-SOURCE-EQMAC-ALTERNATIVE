import BandstandCore
import Foundation
import Testing

@Suite struct CoreTests {
    @Test(arguments: [GraphicLayout.ten, .thirtyOne], [44100.0, 48000, 96000])
    func graphicCurvePassesThroughEverySlider(layout: GraphicLayout, fs: Double) {
        var eq = EQSettings()
        eq.layout = layout
        let shape = [6.0, 6, 6, 4, 0, -5, -5, 0, 3, 8]
        eq.graphicGains = layout.frequencies.indices.map { shape[$0 * 10 / layout.frequencies.count] }
        let usable = layout.frequencies.filter { $0 < fs * 0.46 }
        let got = Response.curve(of: eq.bands(sampleRate: fs), at: usable, sampleRate: fs)
        for i in usable.indices { #expect(abs(got[i] - eq.graphicGains[i]) < 0.1, "\(usable[i]) Hz") }
    }

    @Test func graphicSolverStaysSaneAtExtremes() {
        for layout in GraphicLayout.allCases {
            var eq = EQSettings()
            eq.layout = layout
            eq.graphicGains = layout.frequencies.indices.map { $0 % 2 == 0 ? 12 : -12 }
            let bands = eq.bands(sampleRate: 48000)
            #expect(bands.allSatisfy { $0.gain.isFinite && abs($0.gain) <= 30 })
            #expect(Response.peak(of: bands, sampleRate: 48000) < 16)
        }
    }

    /// What the app does whenever a setting changes.
    private func change(_ p: inout DeviceProfile, _ f: (inout DeviceProfile) -> Void) {
        let old = p
        f(&p)
        p.followBass(after: old)
    }

    @Test func bassEffectMovesTheEQInEveryMode() {
        var p = DeviceProfile()
        p.eq.bass = 1
        p.eq.tenGains = [2, -3, 1, 4, 0, 0, 0, 0, 0, 5]
        p.eq.thirtyOneGains[30] = 3
        p.eq.parametric = [Band(frequency: 3000, gain: -2, q: 1)]
        let own = p.eq
        change(&p) { $0.stage.bassOn = true }
        #expect(abs(p.eq.bass - 7.2) < 1e-9 && abs(p.eq.tenGains[1] - 7.2) < 1e-9)
        change(&p) { $0.stage.bassAmount = 1 }
        #expect(p.eq.bass == 12 && p.eq.tenGains[0] == 12 && p.eq.tenGains[1] == 12)
        #expect(p.eq.tenGains[2] > 5 && p.eq.tenGains[2] < 8 && Array(p.eq.tenGains[3...]) == Array(own.tenGains[3...]))
        #expect(p.eq.thirtyOneGains[...6].allSatisfy { $0 == 12 } && p.eq.thirtyOneGains[11...] == own.thirtyOneGains[11...])
        #expect(p.eq.parametric.count == 2 && p.eq.parametric[0].type == .lowShelf && p.eq.parametric[0].gain == 12)
        #expect(EQSettings.sliderRange.contains(p.eq.tenGains.max()!))
        #expect(p.ownEQ == own)
        change(&p) { $0.stage.bassAmount = 0.25 }
        #expect(p.eq.bass == 3 && p.eq.parametric[0].gain == 3 && p.eq.parametric.count == 2)
        change(&p) { $0.stage.bassOn = false }
        #expect(p.eq == own && p.ownLowEnd == nil)
    }

    @Test func bassEffectRespectsOtherChanges() throws {
        var p = DeviceProfile()
        p.eq.mode = .simple
        p.eq.bass = 10
        change(&p) { $0.stage.bassOn = true }  // at 60% this would have lowered the bass
        #expect(abs(p.eq.bass - 10) < 1e-9 && p.stage.bassAmount > 0.83)
        // Survives being saved and loaded.
        p = try JSONDecoder().decode(DeviceProfile.self, from: JSONEncoder().encode(p))
        p.eq.treble = 4  // other tone changes stay when Bass goes off
        change(&p) { $0.stage.bassOn = false }
        #expect(p.eq.bass == 10 && p.eq.treble == 4)
        // A preset chosen meanwhile is what returns.
        change(&p) { $0.stage.bassOn = true; $0.stage.bassAmount = 1 }
        p.eq = Preset.builtIn[4].eq
        p.holdBass(replaced: true)
        #expect(p.eq.tenGains[0] == 12 && p.ownEQ == Preset.builtIn[4].eq)
        // A bass slider moved by hand is kept.
        p.eq.tenGains[0] = 5
        change(&p) { $0.stage.bassOn = false }
        #expect(p.eq.tenGains[0] == 5 && p.eq.tenGains[1] == Preset.builtIn[4].eq.tenGains[1])
        // Settings saved before the link existed.
        var old = DeviceProfile()
        old.stage.bassOn = true
        old.holdBass()
        #expect(abs(old.eq.bass - 7.2) < 1e-9)
    }

    @Test func headroomDoesNotUndoBoosts() {
        for preset in Preset.builtIn {
            var p = DeviceProfile()
            p.eq = preset.eq
            #expect(p.preamp(for: p.eq.bands(sampleRate: 48000), sampleRate: 48000) == 0, "\(preset.name)")
        }
        var p = DeviceProfile()
        p.eq.mode = .simple
        p.eq.bass = 12
        let bands = p.eq.bands(sampleRate: 48000)
        #expect(p.preamp(for: bands, sampleRate: 48000) == 0)
        p.clipGuard = false  // nothing catches peaks now, so full room is needed
        p.stage.bassOn = true
        #expect(p.preamp(for: bands, sampleRate: 48000) < -17)
        p.eq.autoHeadroom = false
        p.eq.manualPreamp = -4
        #expect(p.preamp(for: bands, sampleRate: 48000) == -4)
    }

    @Test func autoHeadroomCancelsLargestBoost() {
        for preset in Preset.builtIn {
            let bands = preset.eq.bands(sampleRate: 48000)
            let pre = preset.eq.preamp(for: bands, sampleRate: 48000)
            #expect(pre <= 0 && pre > -13)
            let top = Response.curve(of: bands, at: Response.axis(2000), sampleRate: 48000).max()!
            #expect(top + pre < 0.05, "\(preset.name)")
        }
    }

    @Test func parsesAutoEqText() throws {
        let eq = try EQText.parse("""
        Preamp: -6.2 dB
        Filter 1: ON LSC Fc 105 Hz Gain 5.5 dB Q 0.70
        Filter 2: ON PK Fc 2,500 Hz Gain -3.1 dB Q 1.41
        Filter 3: OFF HSC Fc 10000 Hz Gain 2.0 dB Q 0.70
        Filter 4: ON None
        """)
        #expect(eq.mode == .parametric && eq.manualPreamp == -6.2 && !eq.autoHeadroom)
        #expect(eq.parametric.count == 3)
        #expect(eq.parametric[0].type == .lowShelf && eq.parametric[0].frequency == 105 && eq.parametric[0].gain == 5.5)
        #expect(eq.parametric[1].frequency == 2500)
        #expect(!eq.parametric[2].enabled)
    }

    @Test func parsesGraphicEQAndRejectsJunk() throws {
        let eq = try EQText.parse("GraphicEQ: 20 -2; 1000 0; 20000 4")
        #expect(eq.layout == .thirtyOne && eq.thirtyOneGains.first == -2 && eq.thirtyOneGains.last == 4)
        #expect(throws: EQText.ParseError.self) { try EQText.parse("hello\nworld") }
    }

    @Test func exportRoundTrips() throws {
        let eq = Preset.builtIn[1].eq
        let back = try EQText.parse(EQText.export(eq, sampleRate: 48000))
        let f = Response.axis(50)
        let a = Response.curve(of: eq.bands(sampleRate: 48000), at: f, sampleRate: 48000)
        let b = Response.curve(of: back.bands(sampleRate: 48000), at: f, sampleRate: 48000)
        for i in f.indices { #expect(abs(a[i] - b[i]) < 0.05) }
    }

    @Test func parsesHeadphoneIndex() {
        let list = HeadphoneCorrection.parseIndex("""
        # Index
        - [Model X (ANC Off)](./lab/over-ear/Model%20X%20(ANC%20Off)) by lab on rig
        - [bad](./../../etc) by x
        """)
        #expect(list.count == 1)
        #expect(list[0].name == "Model X (ANC Off)" && list[0].source == "lab on rig")
        #expect(list[0].fileURL?.absoluteString.hasSuffix("Model%20X%20(ANC%20Off)/Model%20X%20(ANC%20Off)%20ParametricEQ.txt") == true)
    }

    @Test func stateRoundTrips() throws {
        var s = SavedState()
        s.profiles["dev"] = DeviceProfile()
        s.apps["a"] = AppMix()
        let back = try JSONDecoder().decode(SavedState.self, from: JSONEncoder().encode(s))
        #expect(back.profiles == s.profiles && back.apps == s.apps)
    }
}
