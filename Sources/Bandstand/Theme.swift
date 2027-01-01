import SwiftUI

/// Painted ironwork, canvas awning, brass. Noon in light mode, evening in dark.
enum Paint {
    static let lawn = tone(0xDDE8DD, 0x12332B)       // window
    static let plate = tone(0xF3F6EC, 0x0B251F)      // plot
    static let ink = tone(0x17392F, 0xEDF1E2)
    static let inkSoft = tone(0x4B685C, 0x9DB8AA)
    static let awningRed = tone(0xC63D2D, 0xDB5440)
    static let awningCream = tone(0xF6DFB2, 0xF3E3BC)
    static let brass = tone(0x9A6812, 0xE3B04B)
    static let mist = tone(0x9CC2AC, 0x2F6B59)       // spectrum

    private static func tone(_ noon: UInt32, _ evening: UInt32) -> Color {
        func make(_ v: UInt32) -> NSColor {
            NSColor(srgbRed: CGFloat(v >> 16 & 255) / 255, green: CGFloat(v >> 8 & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1)
        }
        let (a, b) = (make(noon), make(evening))
        return Color(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? b : a })
    }
}

extension Font {
    static let sign = Font.system(size: 15, weight: .semibold).width(.expanded)
    static let body13 = Font.system(size: 13)
    static let value = Font.system(size: 12, weight: .medium).monospacedDigit()
    static let small = Font.system(size: 11).monospacedDigit()
}

enum Format {
    static func db(_ v: Double, digits: Int = 1) -> String {
        let r = (v * pow(10, Double(digits))).rounded() / pow(10, Double(digits))
        return r == 0 ? "0 dB" : String(format: "%+.\(digits)f dB", r)
    }
    static func gain(_ v: Double) -> String {
        let r = (v * 10).rounded() / 10
        return r == 0 ? "0" : String(format: "%+.1f", r)
    }
    static func hz(_ v: Double) -> String {
        if v < 1000 { return v < 100 && v != v.rounded() ? String(format: "%.1f", v) : String(format: "%.0f", v) }
        let k = v / 1000
        return k == k.rounded() ? String(format: "%.0fk", k) : String(format: "%.2gk", k)
    }
    static func percent(_ v: Double) -> String { "\(Int((v * 100).rounded()))%" }
}
