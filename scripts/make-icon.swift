// Draws the Bandstand icon: a striped awning whose top edge is an EQ curve, on painted ironwork green.
import AppKit

let out = URL(filePath: CommandLine.arguments[1])
func color(_ v: Int) -> NSColor { NSColor(srgbRed: CGFloat(v >> 16 & 255) / 255, green: CGFloat(v >> 8 & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1) }

func draw(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px) / 1024
    let t = NSAffineTransform(); t.scale(by: s); t.concat()
    let body = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 186, yRadius: 186)
    NSGradient(starting: color(0x1E5243), ending: color(0x0E2D25))!.draw(in: body, angle: -90)

    let left: CGFloat = 212, right: CGFloat = 812, hem: CGFloat = 470, stripes = 7
    func top(_ x: CGFloat) -> CGFloat {
        let u = (x - left) / (right - left)
        return hem + 90 + 200 * exp(-pow((u - 0.36) / 0.2, 2)) + 95 * exp(-pow((u - 0.84) / 0.13, 2))
    }
    let w = (right - left) / CGFloat(stripes)
    for x in [left + 14, right - 14] {  // posts
        color(0xE3B04B).setFill()
        NSBezierPath(roundedRect: NSRect(x: x - 11, y: 262, width: 22, height: 240), xRadius: 11, yRadius: 11).fill()
    }
    NSBezierPath(roundedRect: NSRect(x: left - 26, y: 240, width: right - left + 52, height: 34), xRadius: 17, yRadius: 17).fill()
    for i in 0..<stripes {
        let a = left + CGFloat(i) * w, b = a + w, p = NSBezierPath()
        p.move(to: NSPoint(x: a, y: hem))
        for k in 0...24 { let x = a + w * CGFloat(k) / 24; p.line(to: NSPoint(x: x, y: top(x))) }
        p.line(to: NSPoint(x: b, y: hem))
        p.curve(to: NSPoint(x: a, y: hem), controlPoint1: NSPoint(x: b - 4, y: hem - 58), controlPoint2: NSPoint(x: a + 4, y: hem - 58))
        color(i % 2 == 0 ? 0xDB5440 : 0xF6E6C2).setFill()
        p.fill()
    }
    let line = NSBezierPath()
    line.move(to: NSPoint(x: left - 8, y: top(left)))
    for k in 0...200 { let x = left + (right - left) * CGFloat(k) / 200; line.line(to: NSPoint(x: x, y: top(x))) }
    line.line(to: NSPoint(x: right + 8, y: top(right)))
    line.lineWidth = 24; line.lineCapStyle = .round; line.lineJoinStyle = .round
    color(0xEDF1E2).setStroke(); line.stroke()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}
try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    try! draw(size).write(to: out.appending(path: "icon_\(size)x\(size).png"))
    try! draw(size * 2).write(to: out.appending(path: "icon_\(size)x\(size)@2x.png"))
}
