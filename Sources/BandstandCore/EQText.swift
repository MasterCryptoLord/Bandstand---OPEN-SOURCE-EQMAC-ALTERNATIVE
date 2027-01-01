import Foundation

/// Reads and writes the plain-text filter format shared by Equalizer APO, AutoEq and REW.
public enum EQText {
    public enum ParseError: LocalizedError {
        case nothingFound
        public var errorDescription: String? {
            "No filters found. Bandstand reads Equalizer APO and AutoEq text, with lines like “Filter 1: ON PK Fc 105 Hz Gain 5.5 dB Q 0.70”."
        }
    }

    public static func parse(_ text: String) throws -> EQSettings {
        var bands: [Band] = []
        var preamp: Double?
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            let lower = line.lowercased()
            if lower.hasPrefix("preamp") {
                preamp = numbers(in: line).first
            } else if lower.hasPrefix("graphiceq") {
                if let eq = graphic(line) { return eq }
            } else if lower.hasPrefix("filter"), let band = filter(line) {
                bands.append(band)
            }
        }
        guard !bands.isEmpty else { throw ParseError.nothingFound }
        return EQSettings(parametric: Array(bands.prefix(64)), preamp: preamp.map { min(12, max(-30, $0)) })
    }

    static func filter(_ line: String) -> Band? {
        guard let colon = line.firstIndex(of: ":") else { return nil }
        let words = line[line.index(after: colon)...].split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard words.count >= 2 else { return nil }
        let kinds: [String: FilterType] = [
            "PK": .bell, "PEQ": .bell, "MODAL": .bell, "LS": .lowShelf, "LSC": .lowShelf, "LSQ": .lowShelf,
            "HS": .highShelf, "HSC": .highShelf, "HSQ": .highShelf, "LP": .lowPass, "LPQ": .lowPass,
            "HP": .highPass, "HPQ": .highPass, "NO": .notch, "BP": .bandPass,
        ]
        guard let type = kinds[words[1].uppercased()] else { return nil }
        func value(after key: String) -> Double? {
            guard let i = words.firstIndex(where: { $0.caseInsensitiveCompare(key) == .orderedSame }), i + 1 < words.count
            else { return nil }
            return number(words[i + 1])
        }
        guard let freq = value(after: "Fc"), freq > 0 else { return nil }
        let gain = value(after: "Gain") ?? 0
        let q = value(after: "Q") ?? (type == .notch ? 30 : 0.7071)
        return Band(
            type: type, frequency: freq.clamped(to: Band.frequencyRange), gain: gain.clamped(to: Band.gainRange),
            q: q.clamped(to: Band.qRange), enabled: words[0].uppercased() == "ON")
    }

    static func graphic(_ line: String) -> EQSettings? {
        guard let colon = line.firstIndex(of: ":") else { return nil }
        let points = line[line.index(after: colon)...].split(separator: ";").compactMap { pair -> (Double, Double)? in
            let n = pair.split(separator: " ").compactMap { number(String($0)) }
            return n.count == 2 && n[0] > 0 ? (n[0], n[1]) : nil
        }.sorted { $0.0 < $1.0 }
        guard points.count >= 2 else { return nil }
        var eq = EQSettings()
        eq.layout = .thirtyOne
        eq.thirtyOneGains = GraphicLayout.thirtyOne.frequencies.map { f in
            guard let hi = points.firstIndex(where: { $0.0 >= f }) else { return points.last!.1 }
            guard hi > 0 else { return points[0].1 }
            let (a, b) = (points[hi - 1], points[hi])
            return a.1 + (b.1 - a.1) * log(f / a.0) / log(b.0 / a.0)
        }.map { $0.clamped(to: EQSettings.sliderRange) }
        return eq
    }

    public static func export(_ eq: EQSettings, sampleRate: Double) -> String {
        let bands = eq.bands(sampleRate: sampleRate)
        let codes: [FilterType: String] = [
            .bell: "PK", .lowShelf: "LSC", .highShelf: "HSC", .lowPass: "LPQ", .highPass: "HPQ", .notch: "NO", .bandPass: "BP",
        ]
        func f(_ v: Double, _ digits: Int) -> String {
            String(format: "%.\(digits)f", locale: Locale(identifier: "en_US_POSIX"), v)
        }
        var lines = ["Preamp: \(f(eq.preamp(for: bands, sampleRate: sampleRate), 1)) dB"]
        for (i, b) in bands.enumerated() {
            let gain = b.type.hasGain ? " Gain \(f(b.gain, 2)) dB" : ""
            lines.append("Filter \(i + 1): \(b.enabled ? "ON" : "OFF") \(codes[b.type]!) Fc \(f(b.frequency, 1)) Hz\(gain) Q \(f(b.q, 3))")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    static func number(_ s: String) -> Double? {
        // "2,500" is a thousands separator, "0,71" a decimal comma.
        let grouped = s.range(of: #"^-?[1-9]\d{0,2}(,\d{3})+(\.\d+)?$"#, options: .regularExpression) != nil
        let v = Double(s.replacingOccurrences(of: ",", with: grouped ? "" : "."))
        return v?.isFinite == true ? v : nil
    }
    static func numbers(in s: String) -> [Double] {
        s.split(whereSeparator: { $0 == " " || $0 == ":" || $0 == "\t" }).compactMap { number(String($0)) }
    }
}

/// The open AutoEq collection of measured headphone corrections (MIT licensed).
public struct HeadphoneCorrection: Hashable, Identifiable, Sendable {
    public static let root = "https://raw.githubusercontent.com/jaakkopasanen/AutoEq/master/results/"
    public static let indexURL = URL(string: root + "INDEX.md")!

    public var name: String
    public var source: String
    public var path: String
    public var id: String { path }

    public var fileURL: URL? {
        guard let folder = path.split(separator: "/").last else { return nil }
        return URL(string: Self.root + path + "/" + folder + "%20ParametricEQ.txt")
    }

    public static func parseIndex(_ text: String) -> [HeadphoneCorrection] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            guard line.hasPrefix("- ["), let mid = line.range(of: "](./"),
                let end = line.range(of: ") by ", options: .backwards), mid.upperBound < end.lowerBound
            else { return nil }
            let path = String(line[mid.upperBound..<end.lowerBound])
            guard !path.contains("..") else { return nil }
            return .init(
                name: String(line[line.index(line.startIndex, offsetBy: 3)..<mid.lowerBound]),
                source: String(line[end.upperBound...]), path: path)
        }
    }
}

extension Comparable {
    public func clamped(to r: ClosedRange<Self>) -> Self { min(r.upperBound, max(r.lowerBound, self)) }
}
