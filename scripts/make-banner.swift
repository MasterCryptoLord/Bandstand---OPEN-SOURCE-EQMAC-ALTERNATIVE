// Draws docs/images/banner.png: an evening concert where the bandstand's awning is an EQ curve and the notes are the band.
// swift scripts/make-banner.swift docs/images/banner.png
import AppKit

let W: CGFloat = 1600, H: CGFloat = 620
func color(_ v: Int, _ a: CGFloat = 1) -> NSColor { NSColor(srgbRed: CGFloat(v >> 16 & 255) / 255, green: CGFloat(v >> 8 & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: a) }
let red = color(0xDB5440), cream = color(0xF6E6C2), brass = color(0xE3B04B), ink = color(0x0B251F), pale = color(0xEDF1E2)
func oval(_ x: CGFloat, _ y: CGFloat, _ rx: CGFloat, _ ry: CGFloat, _ c: NSColor) { c.setFill(); NSBezierPath(ovalIn: NSRect(x: x - rx, y: y - ry, width: rx * 2, height: ry * 2)).fill() }
func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat, _ c: NSColor) { c.setFill(); NSBezierPath(roundedRect: NSRect(x: x, y: y, width: w, height: h), xRadius: r, yRadius: r).fill() }
func stroke(_ w: CGFloat, _ c: NSColor, _ make: (NSBezierPath) -> Void) { let p = NSBezierPath(); p.lineWidth = w; p.lineCapStyle = .round; p.lineJoinStyle = .round; make(p); c.setStroke(); p.stroke() }

let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(W), pixelsHigh: Int(H), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                           isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: W, height: H), xRadius: 36, yRadius: 36).addClip()
NSGradient(colors: [color(0x0E2D25), color(0x1E5243), color(0x3C7A63)])!.draw(in: NSRect(x: 0, y: 0, width: W, height: H), angle: -90)

// Moon, stars, hills.
oval(1330, 500, 46, 46, cream); oval(1350, 512, 40, 40, color(0x174236))
var seed: UInt64 = 7
func rnd() -> CGFloat { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return CGFloat(seed >> 40) / CGFloat(1 << 24) }
for _ in 0..<60 { let r = 1 + rnd() * 2; oval(rnd() * W, 330 + rnd() * 280, r, r, cream.withAlphaComponent(0.25 + rnd() * 0.5)) }
func hill(_ base: CGFloat, _ amp: CGFloat, _ phase: CGFloat, _ c: NSColor) {
    let p = NSBezierPath(); p.move(to: .zero)
    for i in 0...160 { let x = W * CGFloat(i) / 160; p.line(to: NSPoint(x: x, y: base + amp * sin(x / 210 + phase) + amp * 0.5 * sin(x / 97 + phase * 2))) }
    p.line(to: NSPoint(x: W, y: 0)); c.setFill(); p.fill()
}
hill(190, 30, 0.6, color(0x2A6451)); hill(120, 20, 2.4, color(0x1B4B3D))
for (x, s) in [(95, 1.0), (215, 0.75), (1395, 0.8), (1510, 1.05)] as [(CGFloat, CGFloat)] {  // round trees
    box(x - 7 * s, 90, 14 * s, 90 * s, 6, color(0x6B4A24)); oval(x, 215 * s + 20, 58 * s, 66 * s, color(0x123B30)); oval(x - 14 * s, 232 * s + 20, 30 * s, 34 * s, color(0x1A4F40))
}

// String of lamps from tree to roof.
for (a, b) in [(NSPoint(x: 100, y: 300), NSPoint(x: 470, y: 352)), (NSPoint(x: 1130, y: 352), NSPoint(x: 1505, y: 310))] {
    let m = NSPoint(x: (a.x + b.x) / 2, y: min(a.y, b.y) - 50)
    stroke(3, ink) { $0.move(to: a); $0.curve(to: b, controlPoint1: m, controlPoint2: m) }
    for i in 1...6 {
        let t = CGFloat(i) / 7, u = 1 - t
        let x = u * u * u * a.x + 3 * u * t * m.x + t * t * t * b.x, y = u * u * u * a.y + 3 * u * t * m.y + t * t * t * b.y
        oval(x, y - 9, 24, 24, brass.withAlphaComponent(0.16)); oval(x, y - 9, 8, 10, brass)
    }
}

// The stand: floor, steps, posts, rail, awning.
let left: CGFloat = 450, right: CGFloat = 1150, hem: CGFloat = 372
box(left + 20, 120, right - left - 40, 250, 10, color(0xE3B04B, 0.14))
box(left - 24, 92, right - left + 48, 34, 10, cream); box(left - 6, 62, right - left + 12, 32, 8, red)
box(720, 40, 160, 24, 6, cream); box(695, 20, 210, 22, 6, red)
for x in [left + 16, left + 176, right - 176, right - 16] { box(x - 7, 124, 14, 260, 7, brass) }
func top(_ x: CGFloat) -> CGFloat { let u = (x - left) / (right - left); return hem + 46 + 145 * exp(-pow((u - 0.34) / 0.17, 2)) + 78 * exp(-pow((u - 0.82) / 0.12, 2)) }
let n = 14, w = (right - left + 40) / CGFloat(n)
for i in 0..<n {
    let a = left - 20 + CGFloat(i) * w, b = a + w, p = NSBezierPath()
    p.move(to: NSPoint(x: a, y: hem)); for k in 0...16 { let x = a + w * CGFloat(k) / 16; p.line(to: NSPoint(x: x, y: top(x))) }
    p.line(to: NSPoint(x: b, y: hem)); p.curve(to: NSPoint(x: a, y: hem), controlPoint1: NSPoint(x: b - 2, y: hem - 36), controlPoint2: NSPoint(x: a + 2, y: hem - 36))
    (i % 2 == 0 ? red : cream).setFill(); p.fill()
}
stroke(13, pale) { p in p.move(to: NSPoint(x: left - 26, y: top(left - 26))); for k in 1...200 { let x = left - 26 + (right - left + 52) * CGFloat(k) / 200; p.line(to: NSPoint(x: x, y: top(x))) } }
for u in [0.34, 0.60, 0.82] as [CGFloat] { let x = left + u * (right - left); oval(x, top(x), 15, 15, ink); oval(x, top(x), 9, 9, brass) }

// The band: notes with faces.
func face(_ x: CGFloat, _ y: CGFloat, _ s: CGFloat, singing: Bool, _ cheek: NSColor) {
    for d in [-1, 1] as [CGFloat] { oval(x + d * 13 * s, y + 6 * s, 4.5 * s, 6 * s, ink); oval(x + d * 13 * s + 1.5 * s, y + 8.5 * s, 1.6 * s, 2 * s, .white); oval(x + d * 24 * s, y - 5 * s, 6 * s, 4 * s, cheek) }
    if singing { oval(x, y - 9 * s, 6 * s, 7.5 * s, ink); oval(x, y - 12 * s, 3.5 * s, 3 * s, red) }
    else { stroke(3 * s, ink) { $0.move(to: NSPoint(x: x - 7 * s, y: y - 5 * s)); $0.curve(to: NSPoint(x: x + 7 * s, y: y - 5 * s), controlPoint1: NSPoint(x: x - 4 * s, y: y - 12 * s), controlPoint2: NSPoint(x: x + 4 * s, y: y - 12 * s)) } }
}
func legs(_ x: CGFloat, _ y: CGFloat, _ c: NSColor) { for d in [-15, 15] as [CGFloat] { stroke(6, c) { $0.move(to: NSPoint(x: x + d, y: y)); $0.line(to: NSPoint(x: x + d, y: 129)); $0.line(to: NSPoint(x: x + d + (d > 0 ? 8 : -8), y: 129)) } } }
func note(_ x: CGFloat, _ c: NSColor, _ s: CGFloat, flag: Bool, singing: Bool, _ cheek: NSColor) {
    let y = 148 + 31 * s
    legs(x, y - 20 * s, c)
    stroke(9 * s, c) { $0.move(to: NSPoint(x: x + 36 * s, y: y + 6)); $0.line(to: NSPoint(x: x + 36 * s, y: y + 118 * s)) }
    if flag { stroke(9 * s, c) { $0.move(to: NSPoint(x: x + 36 * s, y: y + 118 * s)); $0.curve(to: NSPoint(x: x + 66 * s, y: y + 62 * s), controlPoint1: NSPoint(x: x + 42 * s, y: y + 92 * s), controlPoint2: NSPoint(x: x + 74 * s, y: y + 92 * s)) } }
    oval(x, y, 42 * s, 33 * s, c); face(x, y, s, singing: singing, cheek)
}
note(545, cream, 1.0, flag: true, singing: true, color(0xF0A08A))
note(1044, color(0x8FD0B4), 1.05, flag: true, singing: false, color(0xF0A08A))
// Two joined notes in the middle, arms up.
let pair = color(0xF2C65E), y0: CGFloat = 178
for x in [745, 860] as [CGFloat] { legs(x, 160, pair); stroke(9, pair) { $0.move(to: NSPoint(x: x + 36, y: y0)); $0.line(to: NSPoint(x: x + 36, y: y0 + 112)) }; oval(x, y0, 41, 32, pair) }
box(776, y0 + 92, 125, 25, 6, pair); face(745, y0, 1, singing: false, color(0xE98468)); face(860, y0, 1, singing: true, color(0xE98468))
// Front rail, and little sounds drifting off.
for (x, y, s) in [(330, 400, 0.9), (275, 470, 0.6), (1215, 430, 0.8), (1262, 360, 0.55)] as [(CGFloat, CGFloat, CGFloat)] {
    oval(x, y, 13 * s, 10 * s, pale.withAlphaComponent(0.8)); stroke(4 * s, pale.withAlphaComponent(0.8)) { $0.move(to: NSPoint(x: x + 11 * s, y: y)); $0.line(to: NSPoint(x: x + 11 * s, y: y + 40 * s)); $0.line(to: NSPoint(x: x + 24 * s, y: y + 28 * s)) }
}
for i in 0..<46 { let x = rnd() * W, h = 8 + rnd() * 16; guard x < 420 || x > 1180 else { continue }; stroke(3, color(0x3C7A63)) { $0.move(to: NSPoint(x: x, y: 8 + CGFloat(i % 5) * 9)); $0.line(to: NSPoint(x: x + 4, y: 8 + CGFloat(i % 5) * 9 + h)) } }
try! rep.representation(using: .png, properties: [:])!.write(to: URL(filePath: CommandLine.arguments[1]))
