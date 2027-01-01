import BandstandCore
import SwiftUI
import UniformTypeIdentifiers

struct MainView: View {
    @Environment(Studio.self) private var studio
    @State private var selection: Band.ID?
    @State private var sheet: Sheet?
    @State private var importing = false
    @State private var exporting = false

    enum Sheet: String, Identifiable { case save, headphones; var id: String { rawValue } }

    var body: some View {
        VStack(spacing: 12) {
            header
            Notices()
            PlotView(selection: $selection).frame(minHeight: 200)
            BandStrip(selection: $selection)
            HStack(alignment: .top, spacing: 26) {
                MixerView().frame(maxWidth: .infinity, alignment: .topLeading)
                EffectsView().frame(width: 296)
                OutputView().frame(width: 312)
            }
            .frame(height: 335)
        }
        .padding(EdgeInsets(top: 6, leading: 20, bottom: 18, trailing: 20))
        .frame(minWidth: 1080, minHeight: 799)
        .background(Paint.lawn)
        .foregroundStyle(Paint.ink)
        .tint(Paint.brass)
        .sheet(item: $sheet) { which in
            switch which {
            case .save: SavePresetSheet()
            case .headphones: HeadphoneSheet()
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.plainText]) { result in
            guard case .success(let url) = result else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            if let text = try? String(contentsOf: url, encoding: .utf8) {
                studio.importText(text, named: url.deletingPathExtension().lastPathComponent)
            } else {
                studio.message = "Could not read \(url.lastPathComponent) as text."
            }
        }
        .fileExporter(isPresented: $exporting, document: TextFile(text: EQText.export(studio.eq, sampleRate: studio.sampleRate)),
                      contentType: .plainText, defaultFilename: studio.profile.presetName ?? "Bandstand EQ") { result in
            if case .failure(let e) = result { studio.message = "Could not export: \(e.localizedDescription)" }
        }
        .alert("Bandstand", isPresented: Binding(get: { studio.message != nil }, set: { if !$0 { studio.message = nil } })) {
            Button("OK") {}
        } message: { Text(studio.message ?? "") }
    }

    private var header: some View {
        HStack(spacing: 14) {
            PowerButton()
            VStack(alignment: .leading, spacing: 1) {
                Text(studio.device?.name ?? "No output").font(.sign).lineLimit(1)
                Text(statusLine).font(.small).foregroundStyle(Paint.inkSoft).lineLimit(1)
            }
            Spacer(minLength: 12)
            Picker("Mode", selection: Binding(get: { studio.eq.mode }, set: { m in studio.edit("mode") { $0.mode = m } })) {
                ForEach(EQMode.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            presetMenu
            Toggle("Hear original", isOn: Binding(get: { studio.hearOriginal }, set: { studio.hearOriginal = $0 }))
                .toggleStyle(.button).help("Lift the EQ and effects out to compare. Your settings stay put.")
                .keyboardShortcut("b", modifiers: .command)
        }
    }

    private var statusLine: String {
        guard studio.enabled else { return "Off. Sound is untouched." }
        switch studio.status {
        case .running(let rate, let latency):
            return "Playing at \(String(format: "%g", rate / 1000)) kHz, \(Int((latency * 1000).rounded())) ms delay"
        case .failed: return "Stopped after a problem. Sound is untouched."
        case .off: return studio.permission == .allowed ? "Starting" : "Waiting for permission"
        }
    }

    private var presetMenu: some View {
        Menu {
            PresetItems()
            Divider()
            Button("Save as preset") { sheet = .save }
            Button("Find headphone correction") { sheet = .headphones }
            Divider()
            Button("Import filters from file") { importing = true }
            Button("Paste filters") {
                studio.importText(NSPasteboard.general.string(forType: .string) ?? "", named: nil)
            }
            Button("Export filters") { exporting = true }
            if !studio.state.presets.isEmpty {
                Menu("Delete preset") {
                    ForEach(studio.state.presets) { p in Button(p.name) { studio.deletePreset(p) } }
                }
            }
        } label: { Text(studio.profile.presetName ?? "Custom").lineLimit(1) }
            .frame(width: 170)
            .accessibilityLabel("Preset")
    }
}

struct PresetItems: View {
    @Environment(Studio.self) private var studio
    var body: some View {
        ForEach(Preset.builtIn) { p in Button(p.name) { studio.use(p) } }
        if !studio.state.presets.isEmpty {
            Section("Yours") { ForEach(studio.state.presets) { p in Button(p.name) { studio.use(p) } } }
        }
    }
}

struct PowerButton: View {
    @Environment(Studio.self) private var studio
    var body: some View {
        Button { studio.enabled.toggle() } label: {
            Image(systemName: "power").font(.system(size: 15, weight: .bold))
                .foregroundStyle(studio.enabled ? Paint.plate : Paint.inkSoft)
                .frame(width: 34, height: 34)
                .background(studio.enabled ? Paint.awningRed : Paint.plate, in: Circle())
                .overlay(Circle().strokeBorder(Paint.ink.opacity(studio.enabled ? 0 : 0.25), lineWidth: 1.5))
        }
        .buttonStyle(.plain)
        .help(studio.enabled ? "Turn Bandstand off" : "Turn Bandstand on")
        .accessibilityLabel(studio.enabled ? "Turn off" : "Turn on")
    }
}

/// Things that stop the sound being what you expect, each with its fix.
struct Notices: View {
    @Environment(Studio.self) private var studio
    var stacked = false
    var body: some View {
        if studio.enabled && studio.permission != .allowed {
            notice(studio.permission == .denied
                   ? "Bandstand isn’t allowed to hear your Mac’s audio. Turn it on under System Audio Recording Only."
                   : "To shape sound, Bandstand needs to hear what your Mac plays. Audio is processed here and never recorded or sent anywhere.",
                   studio.permission == .denied ? "Open System Settings" : "Allow audio access") { studio.askForPermission() }
        }
        if case .failed(let why) = studio.status, studio.enabled {
            notice(why + " Sound is playing without the EQ.", "Try again") { studio.enabled = false; studio.enabled = true }
        }
        if studio.rivalRunning {
            notice("eqMac is running too, so sound may be equalized twice.", "Quit eqMac") { studio.quitRival() }
        }
    }

    private func notice(_ text: String, _ action: String, perform: @escaping () -> Void) -> some View {
        let words = Text(text).font(.body13).fixedSize(horizontal: false, vertical: true)
        let button = Button(action, action: perform).fixedSize()
        return Group {
            if stacked {
                VStack(alignment: .leading, spacing: 9) { words; button }.frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack(spacing: 14) { words; Spacer(minLength: 8); button }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
        .background(Paint.awningCream.opacity(0.35), in: RoundedRectangle(cornerRadius: 9))
    }
}

/// Exact values for whatever the plot is showing.
struct BandStrip: View {
    @Environment(Studio.self) private var studio
    @Binding var selection: Band.ID?

    var body: some View {
        switch studio.eq.mode {
        case .simple:
            HStack(spacing: 30) {
                slider("Bass", studio.eq.bass) { v in studio.edit("bass") { $0.bass = v } }
                slider("Middle", studio.eq.mid) { v in studio.edit("mid") { $0.mid = v } }
                slider("Treble", studio.eq.treble) { v in studio.edit("treble") { $0.treble = v } }
            }
            .padding(.horizontal, 20).frame(height: 46)
        case .graphic: graphic
        case .parametric: parametric
        }
    }

    private func slider(_ name: String, _ v: Double, _ set: @escaping (Double) -> Void) -> some View {
        LabeledSlider(name: name, value: v, range: EQSettings.sliderRange, text: Format.db(v), reset: 0, set: set)
    }

    private var graphic: some View {
        VStack(spacing: 6) {
            GeometryReader { geo in
                let s = PlotScale(size: CGSize(width: geo.size.width, height: 100), range: 15)
                let freqs = studio.eq.layout.frequencies, tight = freqs.count > 12
                ForEach(GraphicPoint.all(studio.eq)) { p in
                    VStack(spacing: 1) {
                        Text(Format.gain(p.gain)).font(tight ? .system(size: 10).monospacedDigit() : .value)
                        Text(Format.hz(p.frequency)).font(.system(size: tight ? 9 : 11)).foregroundStyle(Paint.inkSoft)
                    }
                    .fixedSize().position(x: s.x(p.frequency), y: 15)
                }
            }
            .frame(height: 30).accessibilityHidden(true)
            HStack {
                Picker("Bands", selection: Binding(get: { studio.eq.layout }, set: { l in studio.edit("layout") { $0.layout = l } })) {
                    ForEach(GraphicLayout.allCases) { Text("\($0.rawValue) bands").tag($0) }
                }
                .labelsHidden().fixedSize()
                Spacer()
                Button("Reset to flat") { studio.flatten() }.disabled(studio.eq.isFlat)
                Button("Edit as parametric") { studio.convertToParametric() }.help("Turn these sliders into free bands with the same sound")
            }
            .controlSize(.small)
        }
    }

    private var parametric: some View {
        VStack(alignment: .leading, spacing: 6) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(Array(studio.eq.parametric.enumerated()), id: \.element.id) { i, band in
                            ParametricRow(band: band, index: i, selected: selection == band.id).id(band.id)
                                .onTapGesture { selection = band.id }
                        }
                    }
                }
                .onChange(of: selection) { _, id in if let id { proxy.scrollTo(id) } }
            }
            .frame(height: 118)
            HStack {
                Button("Add band") {
                    let b = Band(frequency: 1000)
                    studio.edit("add \(b.id)") { $0.parametric.append(b) }
                    selection = b.id
                }
                .disabled(studio.eq.parametric.count >= 64)
                Spacer()
                Button("Remove all") { studio.flatten() }.disabled(studio.eq.parametric.isEmpty)
            }
            .controlSize(.small)
        }
    }
}

struct ParametricRow: View {
    @Environment(Studio.self) private var studio
    var band: Band
    var index: Int
    var selected: Bool

    var body: some View {
        HStack(spacing: 12) {
            Toggle("Band \(index + 1)", isOn: bind(\.enabled, "enabled")).toggleStyle(.checkbox).labelsHidden()
            Text("\(index + 1)").font(.value).frame(width: 18, alignment: .trailing)
            Picker("Shape", selection: bind(\.type, "type")) { ForEach(FilterType.allCases) { Text($0.title).tag($0) } }
                .labelsHidden().frame(width: 112)
            NumberField(name: "Frequency", unit: "Hz", value: band.frequency, range: Band.frequencyRange, digits: 0) { v in edit("freq") { $0.frequency = v } }
            NumberField(name: "Gain", unit: "dB", value: band.gain, range: Band.gainRange, digits: 1) { v in edit("gain") { $0.gain = v } }
                .disabled(!band.type.hasGain).opacity(band.type.hasGain ? 1 : 0.35)
            NumberField(name: "Q", unit: "Q", value: band.q, range: Band.qRange, digits: 2) { v in edit("q") { $0.q = v } }
            Spacer()
            Button { studio.edit("remove \(band.id)") { $0.parametric.removeAll { $0.id == band.id } } } label: { Image(systemName: "minus.circle") }
                .buttonStyle(.plain).foregroundStyle(Paint.inkSoft).accessibilityLabel("Remove band \(index + 1)").help("Remove band")
        }
        .controlSize(.small)
        .padding(.horizontal, 10).padding(.vertical, 4)
        .background(selected ? Paint.plate : .clear, in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
    }

    private func edit(_ key: String, _ body: (inout Band) -> Void) {
        studio.edit("\(key) \(band.id)") { eq in
            if let i = eq.parametric.firstIndex(where: { $0.id == band.id }) { body(&eq.parametric[i]) }
        }
    }
    private func bind<T>(_ path: WritableKeyPath<Band, T>, _ key: String) -> Binding<T> {
        Binding(get: { band[keyPath: path] }, set: { v in edit(key) { $0[keyPath: path] = v } })
    }
}

struct NumberField: View {
    var name: String, unit: String
    var value: Double
    var range: ClosedRange<Double>
    var digits: Int
    var set: (Double) -> Void
    @FocusState private var focused: Bool
    @State private var draft = ""

    var body: some View {
        HStack(spacing: 4) {
            TextField(name, text: $draft).textFieldStyle(.roundedBorder).font(.value).multilineTextAlignment(.trailing)
                .frame(width: 66).focused($focused).onSubmit(commit)
                .onChange(of: focused) { _, now in if !now { commit() } }
                .onChange(of: value, initial: true) { _, _ in if !focused { show() } }
                .accessibilityLabel(name)
            Text(unit).font(.small).foregroundStyle(Paint.inkSoft)
        }
    }
    private func show() { draft = String(format: "%.\(digits)f", value) }
    private func commit() {
        if let v = Double(draft.replacingOccurrences(of: ",", with: ".")), v.isFinite,
           draft != String(format: "%.\(digits)f", value) { set(v.clamped(to: range)) }
        show()
    }
}

struct LabeledSlider: View {
    var name: String
    var value: Double
    var range: ClosedRange<Double>
    var text: String
    var reset: Double
    var set: (Double) -> Void

    var body: some View {
        HStack(spacing: 10) {
            Text(name).font(.body13).frame(width: 66, alignment: .leading)
            Slider(value: Binding(get: { value }, set: set), in: range) { Text(name) }.labelsHidden().controlSize(.small)
            Text(text).font(.value).foregroundStyle(Paint.inkSoft).frame(width: 58, alignment: .trailing)
                .contentShape(Rectangle()).onTapGesture(count: 2) { set(reset) }.help("Double-click to reset")
        }
        .accessibilityElement(children: .contain)
    }
}

struct TextFile: FileDocument {
    static let readableContentTypes = [UTType.plainText]
    var text: String
    init(text: String) { self.text = text }
    init(configuration: ReadConfiguration) throws { text = String(decoding: configuration.file.regularFileContents ?? Data(), as: UTF8.self) }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: Data(text.utf8)) }
}
