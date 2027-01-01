import Accelerate
import BandstandDSP
import Foundation

/// Turns the engine's most recent audio into a smoothed, log-spaced spectrum.
@MainActor final class SpectrumAnalyzer {
    static let points = 140
    private let engine: OpaquePointer
    private let size = 8192
    private let fft: vDSP.FFT<DSPSplitComplex>
    private let window: [Float]
    private var after = [Double](repeating: -120, count: points)
    private var before = [Double](repeating: -120, count: points)
    private var lastUpdate = Date.distantPast

    init(engine: OpaquePointer) {
        self.engine = engine
        fft = vDSP.FFT(log2n: 13, radix: .radix2, ofType: DSPSplitComplex.self)!
        window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: 8192, isHalfWindow: false)
    }

    /// Levels in dB, tilted 3 dB per octave so music reads as roughly level.
    func read(sampleRate: Double, at date: Date) -> (before: [Double], after: [Double]) {
        let dt = min(0.2, date.timeIntervalSince(lastUpdate))
        guard dt > 0.005 else { return (before, after) }
        lastUpdate = date
        let fall = 60 * dt  // dB
        for (processed, path) in [(true, \SpectrumAnalyzer.after), (false, \.before)] {
            let new = levels(processed: processed, sampleRate: sampleRate)
            for i in new.indices {
                let old = self[keyPath: path][i]
                self[keyPath: path][i] = new[i] > old ? old + (new[i] - old) * min(1, dt * 22) : max(new[i], old - fall)
            }
        }
        return (before, after)
    }

    private func levels(processed: Bool, sampleRate: Double) -> [Double] {
        var x = [Float](repeating: 0, count: size)
        bs_engine_copy_recent(engine, processed, &x, Int32(size))
        vDSP.multiply(x, window, result: &x)
        var re = [Float](repeating: 0, count: size / 2), im = re, mag = re
        re.withUnsafeMutableBufferPointer { r in
            im.withUnsafeMutableBufferPointer { i in
                var split = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                x.withUnsafeBytes { vDSP_ctoz($0.bindMemory(to: DSPComplex.self).baseAddress!, 2, &split, 1, vDSP_Length(size / 2)) }
                fft.forward(input: split, output: &split)
                vDSP.squareMagnitudes(split, result: &mag)
            }
        }
        let bin = sampleRate / Double(size), scale = pow(2.0 / Double(size), 2)
        return (0..<Self.points).map { p in
            let f = 20 * pow(1000, Double(p) / Double(Self.points - 1))
            let half = pow(1000, 0.5 / Double(Self.points - 1))
            let lo = f / half / bin, hi = min(f * half / bin, Double(size / 2 - 1))
            guard lo < Double(size / 2 - 1) else { return -120 }
            var power = 0.0
            if hi - lo < 1 {  // between bins at the low end
                let c = f / bin, i = max(1, Int(c)), t = c - Double(Int(c))
                power = Double(mag[i]) * (1 - t) + Double(mag[min(i + 1, size / 2 - 1)]) * t
            } else {
                for i in max(1, Int(lo.rounded()))...max(1, Int(hi)) { power = max(power, Double(mag[i])) }
            }
            return 10 * log10(power * scale + 1e-12) + 3 * log2(f / 1000)
        }
    }
}
