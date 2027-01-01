import BandstandCore
import SwiftUI

/// The curve, the live spectrum behind it, and the handles you shape it with.
struct PlotView: View {
    @Environment(Studio.self) private var studio
    @Binding var selection: Band.ID?
    @State private var hovered: Band.ID?
    @State private var scrollMonitor: Any?

    static let inset = EdgeInsets(top: 14, leading: 40, bottom: 26, trailing: 22)

    var body: some View {
        GeometryReader { geo in
            let scale = PlotScale(size: geo.size, range: range)
            ZStack(alignment: .topLeading) {
                if studio.showSpectrum && studio.isRunningOrRehearsing {
                    TimelineView(.animation(minimumInterval: 1.0 / 24, paused: !studio.windowSeen)) { t in
                        Canvas { ctx, _ in drawSpectrum(ctx, scale, t.date) }
                    }
                }
                Awning(scale: scale, bands: studio.bands, sampleRate: studio.sampleRate, labelled: studio.eq.mode != .graphic,
                       faded: studio.hearOriginal || !studio.enabled)
                .equatable()
                .contentShape(Rectangle())
                .gesture(SpatialTapGesture(count: 2).onEnded { addBand(at: $0.location, scale) })
                .simultaneousGesture(TapGesture().onEnded { selection = nil })
                .accessibilityLabel("Equalizer curve")
                handles(scale)
            }
        }
        .background(Paint.plate, in: RoundedRectangle(cornerRadius: 14))
        .overlay(alignment: .center) { if studio.eq.mode == .parametric && studio.eq.parametric.isEmpty { emptyHint } }
        .onAppear { watchScroll() }
        .onDisappear { scrollMonitor.map(NSEvent.removeMonitor); scrollMonitor = nil }
    }

    private var emptyHint: some View {
        Text("Double-click anywhere to add a band").font(.body13).foregroundStyle(Paint.inkSoft).padding(.bottom, 90).allowsHitTesting(false)
    }

    private var range: Double {
        let tallest = (studio.bands.map { abs($0.gain) }.max() ?? 0)
        return studio.eq.mode == .parametric && tallest > 14 ? 27 : 15
    }

    // MARK: Drawing

    private func drawSpectrum(_ ctx: GraphicsContext, _ s: PlotScale, _ date: Date) {
        let (before, after) = studio.analyzer.read(sampleRate: studio.sampleRate, at: date)
        func points(_ v: [Double]) -> [CGPoint] {
            v.indices.map { i in
                let x = s.plot.minX + s.plot.width * CGFloat(i) / CGFloat(v.count - 1)
                let level = ((v[i] + 84) / 78).clamped(to: 0...1)
                return CGPoint(x: x, y: s.plot.maxY - s.plot.height * level)
            }
        }
        var fill = Path()
        let a = points(after)
        fill.move(to: CGPoint(x: s.plot.minX, y: s.plot.maxY))
        a.forEach { fill.addLine(to: $0) }
        fill.addLine(to: CGPoint(x: s.plot.maxX, y: s.plot.maxY))
        ctx.fill(fill, with: .color(Paint.mist.opacity(0.55)))
        var line = Path()
        line.addLines(points(before))
        ctx.stroke(line, with: .color(Paint.inkSoft.opacity(0.45)), lineWidth: 1)
    }

    // MARK: Handles

    @ViewBuilder private func handles(_ s: PlotScale) -> some View {
        switch studio.eq.mode {
        case .simple:
            handle(s, 70, studio.eq.bass, "Bass") { v in studio.edit("bass") { $0.bass = v } }
            handle(s, 1000, studio.eq.mid, "Middle") { v in studio.edit("mid") { $0.mid = v } }
            handle(s, 11000, studio.eq.treble, "Treble") { v in studio.edit("treble") { $0.treble = v } }
        case .graphic:
            let freqs = studio.eq.layout.frequencies
            // Values travel with the data: a slider that is being removed must not index the new, shorter list.
            ForEach(GraphicPoint.all(studio.eq)) { p in
                handle(s, p.frequency, p.gain, "\(Format.hz(p.frequency)) hertz", small: freqs.count > 12) { v in
                    studio.edit("slider\(p.index)") { if $0.graphicGains.indices.contains(p.index) { $0.graphicGains[p.index] = v } }
                }
            }
        case .parametric:
            ForEach(Array(studio.eq.parametric.enumerated()), id: \.element.id) { i, band in
                ParametricHandle(band: band, index: i, scale: s, selected: selection == band.id, select: { selection = band.id },
                                 hover: { hovered = $0 ? band.id : (hovered == band.id ? nil : hovered) })
            }
        }
    }

    private func handle(_ s: PlotScale, _ f: Double, _ gain: Double, _ name: String, small: Bool = false, set: @escaping (Double) -> Void) -> some View {
        GainHandle(name: name, gain: gain, scale: s, x: s.x(f), small: small, set: set)
    }

    private func addBand(at p: CGPoint, _ s: PlotScale) {
        guard studio.eq.mode == .parametric, studio.eq.parametric.count < 64 else { return }
        let band = Band(frequency: s.frequency(p.x).clamped(to: Band.frequencyRange), gain: s.db(p.y).clamped(to: Band.gainRange), q: 1)
        studio.edit("add \(band.id)") { $0.parametric.append(band) }
        selection = band.id
    }

    /// Scrolling over a band changes how wide it is.
    private func watchScroll() {
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            guard let id = hovered, let i = studio.eq.parametric.firstIndex(where: { $0.id == id }) else { return event }
            let factor = exp(Double(event.scrollingDeltaY) * (event.hasPreciseScrollingDeltas ? 0.01 : 0.08))
            studio.edit("width \(id)") { $0.parametric[i].q = ($0.parametric[i].q * factor).clamped(to: Band.qRange) }
            return nil
        }
    }
}

/// Grid and curve. Drawn only when one of its inputs changes, not on every spectrum frame.
private struct Awning: View, Equatable {
    var scale: PlotScale
    var bands: [Band]
    var sampleRate: Double
    var labelled: Bool
    var faded: Bool

    var body: some View {
        Canvas { ctx, _ in
            drawGrid(ctx, scale)
            drawAwning(ctx, scale)
        }
    }

    private func drawGrid(_ ctx: GraphicsContext, _ s: PlotScale) {
        for db in stride(from: -24.0, through: 24, by: s.range > 20 ? 12 : 6) where abs(db) < s.range {
            let y = s.y(db)
            var p = Path()
            p.move(to: CGPoint(x: s.plot.minX, y: y))
            p.addLine(to: CGPoint(x: s.plot.maxX, y: y))
            ctx.stroke(p, with: .color(Paint.ink.opacity(db == 0 ? 0.35 : 0.09)), lineWidth: 1)
            ctx.draw(Text(db == 0 ? "0" : String(format: "%+.0f", db)).font(.small).foregroundStyle(Paint.inkSoft),
                     at: CGPoint(x: s.plot.minX - 9, y: y), anchor: .trailing)
        }
        // The graphic mode labels its own bands underneath.
        guard labelled else { return }
        for f in [30.0, 60, 125, 250, 500, 1000, 2000, 4000, 8000, 16000] {
            ctx.draw(Text(Format.hz(f)).font(.small).foregroundStyle(Paint.inkSoft), at: CGPoint(x: s.x(f), y: s.plot.maxY + 13))
        }
    }

    /// Everything between the curve and the zero line is striped canvas, with a scalloped hem.
    private func drawAwning(_ ctx: GraphicsContext, _ s: PlotScale) {
        let step: CGFloat = 2
        let count = Int(s.plot.width / step) + 1
        let xs = (0..<count).map { s.plot.minX + CGFloat($0) * step }
        let curve = Response.curve(of: bands, at: xs.map(s.frequency), sampleRate: sampleRate)
        let ys = curve.map { s.y($0.clamped(to: -s.range...s.range)) }
        let zero = s.y(0)
        let stripes = max(12, Int(s.plot.width / 22)) | 1
        let perStripe = Double(count - 1) / Double(stripes)

        for i in 0..<stripes {
            let a = Int(Double(i) * perStripe), b = Int(Double(i + 1) * perStripe)
            let mid = ys[(a + b) / 2] - zero
            guard abs(mid) > 0.6 else { continue }
            var p = Path()
            p.move(to: CGPoint(x: xs[a], y: zero))
            for k in a...b { p.addLine(to: CGPoint(x: xs[k], y: ys[k])) }
            p.addLine(to: CGPoint(x: xs[b], y: zero))
            let drop = min(11, abs(mid) * 0.45) * (mid < 0 ? 1 : -1)
            p.addQuadCurve(to: CGPoint(x: xs[a], y: zero), control: CGPoint(x: (xs[a] + xs[b]) / 2, y: zero + drop * 1.6))
            let color = i.isMultiple(of: 2) ? Paint.awningRed : Paint.awningCream
            ctx.fill(p, with: .color(color.opacity(faded ? 0.18 : 0.82)))
        }
        var line = Path()
        line.addLines(zip(xs, ys).map { CGPoint(x: $0, y: $1) })
        ctx.stroke(line, with: .color(Paint.ink.opacity(faded ? 0.35 : 1)), style: .init(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
    }
}

struct GraphicPoint: Identifiable {
    var index: Int, frequency: Double, gain: Double
    var id: Double { frequency }
    static func all(_ eq: EQSettings) -> [GraphicPoint] {
        zip(eq.layout.frequencies, eq.graphicGains).enumerated().map { .init(index: $0, frequency: $1.0, gain: $1.1) }
    }
}

struct PlotScale: Equatable {
    var plot: CGRect
    var range: Double

    init(size: CGSize, range: Double) {
        let i = PlotView.inset
        plot = CGRect(x: i.leading, y: i.top, width: max(10, size.width - i.leading - i.trailing), height: max(10, size.height - i.top - i.bottom))
        self.range = range
    }
    func x(_ f: Double) -> CGFloat { plot.minX + plot.width * log(f / 20) / log(1000) }
    func y(_ db: Double) -> CGFloat { plot.midY - plot.height / 2 * db / range }
    func frequency(_ x: CGFloat) -> Double { 20 * pow(1000, Double((x - plot.minX) / plot.width)) }
    func db(_ y: CGFloat) -> Double { Double((plot.midY - y) / (plot.height / 2)) * range }
}

private struct HandleDot: View {
    var size: CGFloat
    var active: Bool
    var label: String?
    var body: some View {
        Circle().fill(active ? Paint.brass : Paint.plate)
            .overlay(Circle().strokeBorder(Paint.ink, lineWidth: 2))
            .overlay { if let label { Text(label).font(.system(size: 9, weight: .bold)).foregroundStyle(active ? Paint.plate : Paint.ink) } }
            .frame(width: size, height: size)
    }
}

/// Moves up and down only.
private struct GainHandle: View {
    var name: String
    var gain: Double
    var scale: PlotScale
    var x: CGFloat
    var small: Bool
    var set: (Double) -> Void
    @State private var start: Double?
    @State private var hovering = false

    var body: some View {
        let active = start != nil || hovering
        ZStack {
            HandleDot(size: small ? 11 : 16, active: active)
            if active {
                Text(Format.db(gain)).font(.value).foregroundStyle(Paint.plate).padding(.horizontal, 7).padding(.vertical, 3)
                    .background(Paint.ink, in: Capsule()).fixedSize().offset(y: gain > 9 ? 24 : -24).allowsHitTesting(false)
            }
        }
        .frame(width: small ? 22 : 34, height: 34)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .onChanged { g in
                let from = start ?? gain
                start = from
                var v = from - Double(g.translation.height / (scale.plot.height / 2)) * scale.range
                if abs(v) < 0.25 { v = 0 }
                set(((v * 10).rounded() / 10).clamped(to: EQSettings.sliderRange))
            }
            .onEnded { _ in start = nil })
        .simultaneousGesture(TapGesture(count: 2).onEnded { set(0) })
        .help("Drag up or down. Double-click to reset.")
        .position(x: x, y: scale.y(gain))
        .zIndex(active ? 1 : 0)
        .accessibilityElement()
        .accessibilityLabel(name)
        .accessibilityValue(Format.db(gain))
        .accessibilityAdjustableAction { set((gain + ($0 == .increment ? 0.5 : -0.5)).clamped(to: EQSettings.sliderRange)) }
    }
}

/// Moves freely: across for frequency, up and down for gain.
private struct ParametricHandle: View {
    @Environment(Studio.self) private var studio
    var band: Band
    var index: Int
    var scale: PlotScale
    var selected: Bool
    var select: () -> Void
    var hover: (Bool) -> Void
    @State private var start: Band?

    var body: some View {
        HandleDot(size: 20, active: selected, label: "\(index + 1)")
            .opacity(band.enabled ? 1 : 0.4)
            .frame(width: 34, height: 34)
            .contentShape(Circle())
            .onHover(perform: hover)
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .onChanged { g in
                    if start == nil { start = band; select() }
                    guard let from = start, g.translation != .zero else { return }
                    let f = scale.frequency(scale.x(from.frequency) + g.translation.width).clamped(to: Band.frequencyRange)
                    let v = (from.gain - Double(g.translation.height / (scale.plot.height / 2)) * scale.range).clamped(to: Band.gainRange)
                    change("move") {
                        $0.frequency = f
                        if $0.type.hasGain { $0.gain = abs(v) < 0.2 ? 0 : (v * 10).rounded() / 10 }
                    }
                }
                .onEnded { _ in start = nil })
            .contextMenu {
                Picker("Shape", selection: Binding(get: { band.type }, set: { t in change("type") { $0.type = t } })) {
                    ForEach(FilterType.allCases) { Text($0.title).tag($0) }
                }
                Button(band.enabled ? "Turn band off" : "Turn band on") { change("enabled") { $0.enabled.toggle() } }
                Divider()
                Button("Remove band", role: .destructive) { studio.edit("remove \(band.id)") { $0.parametric.removeAll { $0.id == band.id } } }
            }
            .help("Drag to move. Scroll to change width.")
            .position(x: scale.x(band.frequency), y: scale.y(band.type.hasGain ? band.gain : 0))
            .zIndex(selected ? 1 : 0)
            .accessibilityElement()
            .accessibilityLabel("Band \(index + 1), \(band.type.title), \(Format.hz(band.frequency)) hertz")
            .accessibilityValue(Format.db(band.gain))
            .accessibilityAdjustableAction { d in
                change("nudge") { $0.gain = ($0.gain + (d == .increment ? 0.5 : -0.5)).clamped(to: Band.gainRange) }
            }
    }

    private func change(_ key: String, _ body: (inout Band) -> Void) {
        studio.edit("\(key) \(band.id)") { eq in
            if let i = eq.parametric.firstIndex(where: { $0.id == band.id }) { body(&eq.parametric[i]) }
        }
    }
}
