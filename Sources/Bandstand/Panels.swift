import BandstandCore
import SwiftUI

struct MixerView: View {
    @Environment(Studio.self) private var studio
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Apps").font(.sign)
            if studio.apps.isEmpty {
                Text("Play something and it will show up here with its own volume.").font(.body13).foregroundStyle(Paint.inkSoft)
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) { ForEach(studio.apps) { AppRow(app: $0) } }.padding(.trailing, 8)
                }
            }
        }
    }
}

struct AppRow: View {
    @Environment(Studio.self) private var studio
    var app: AudioApp
    var compact = false

    var body: some View {
        let mix = studio.mix(for: app)
        HStack(spacing: 9) {
            icon.resizable().frame(width: 20, height: 20)
                .opacity(app.isPlaying ? 1 : 0.55)
            Text(app.name).font(.body13).lineLimit(1).frame(width: compact ? 84 : 92, alignment: .leading).help(app.name)
            Button { change { $0.muted.toggle() } } label: {
                Image(systemName: mix.muted ? "speaker.slash.fill" : "speaker.wave.2.fill").frame(width: 18)
            }
            .buttonStyle(.plain).foregroundStyle(mix.muted ? Paint.awningRed : Paint.inkSoft)
            .help(mix.muted ? "Unmute" : "Mute").accessibilityLabel(mix.muted ? "Unmute \(app.name)" : "Mute \(app.name)")
            VStack(spacing: 2) {
                Slider(value: Binding(get: { mix.volume }, set: { v in change { $0.volume = abs(v - 1) < 0.04 ? 1 : v } }), in: 0...2) { Text("\(app.name) volume") }
                    .labelsHidden().controlSize(.small)
                if !compact { LevelBar(id: app.id) }
            }
            Text(Format.percent(mix.volume)).font(.value).foregroundStyle(Paint.inkSoft).frame(width: 40, alignment: .trailing)
            if !compact {
                Toggle("EQ", isOn: Binding(get: { !mix.bypassEQ }, set: { on in change { $0.bypassEQ = !on } }))
                    .toggleStyle(.button).controlSize(.small).help("Whether the EQ applies to \(app.name)")
            }
        }
    }

    private func change(_ body: (inout AppMix) -> Void) {
        var m = studio.mix(for: app)
        body(&m)
        studio.setMix(m, for: app)
    }
    private var icon: Image {
        Image(nsImage: IconCache.icon(for: app))
    }
}

@MainActor private enum IconCache {
    private static var icons: [String: NSImage] = [:]
    static func icon(for app: AudioApp) -> NSImage {
        if let known = icons[app.id] { return known }
        let icon = app.bundleURL.map { NSWorkspace.shared.icon(forFile: $0.path) } ?? NSWorkspace.shared.icon(for: .application)
        icons[app.id] = icon
        return icon
    }
}

private struct LevelBar: View {
    @Environment(Studio.self) private var studio
    var id: String
    var body: some View {
        if let peak = studio.meters.appPeaks[id] {
            let level = ((20 * log10(max(peak, 1e-5)) + 54) / 54).clamped(to: 0...1)
            GeometryReader { g in
                Capsule().fill(Paint.mist).frame(width: g.size.width * level)
                    .animation(.linear(duration: 0.13), value: level)
            }
            .frame(height: 3).accessibilityHidden(true)
        }
    }
}

struct OutputView: View {
    @Environment(Studio.self) private var studio
    var body: some View {
        let p = studio.profile
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("Output").font(.sign)
                Spacer()
                DevicePicker().frame(maxWidth: 220)
            }
            LabeledSlider(name: "Volume", value: studio.volume, range: 0...1, text: Format.percent(studio.volume), reset: studio.volume) { studio.volume = $0 }
            LabeledSlider(name: "Boost", value: p.boost, range: 0...12, text: Format.db(p.boost), reset: 0) { v in studio.profile.boost = v < 0.2 ? 0 : v }
            LabeledSlider(name: "Balance", value: p.stage.balance, range: -1...1, text: balanceText(p.stage.balance), reset: 0) { v in
                studio.profile.stage.balance = abs(v) < 0.04 ? 0 : v
            }
            LabeledSlider(name: "Width", value: p.stage.width, range: 0...2, text: p.stage.width == 0 ? "Mono" : Format.percent(p.stage.width), reset: 1) { v in
                studio.profile.stage.width = abs(v - 1) < 0.05 ? 1 : v
            }
            LabeledSlider(name: "Crossfeed", value: p.stage.crossfeed, range: 0...1, text: p.stage.crossfeed == 0 ? "Off" : Format.percent(p.stage.crossfeed), reset: 0) { v in
                studio.profile.stage.crossfeed = v < 0.03 ? 0 : v
            }
            .help("Lets each ear hear a little of the other side, like speakers do. Easier on long headphone sessions.")
            HStack(spacing: 14) {
                Toggle("Clip guard", isOn: Binding(get: { p.clipGuard }, set: { studio.profile.clipGuard = $0 }))
                    .help("Catches peaks before they distort")
                Toggle("Auto headroom", isOn: Binding(get: { p.eq.autoHeadroom }, set: { on in
                    let now = (studio.preamp * 10).rounded() / 10
                    studio.edit("headroom") { $0.autoHeadroom = on; if !on { $0.manualPreamp = now } }
                }))
                .help("Makes room for big boosts. With Clip guard on, bass is held only when it would distort, and the rest keeps its volume.")
                Spacer()
                Readout()
            }
            .toggleStyle(.checkbox).controlSize(.small)
            if !p.eq.autoHeadroom {
                LabeledSlider(name: "Preamp", value: p.eq.manualPreamp, range: -24...12, text: Format.db(p.eq.manualPreamp), reset: 0) { v in
                    studio.edit("preamp") { $0.manualPreamp = (v * 10).rounded() / 10 }
                }
            }
        }
    }

    private func balanceText(_ v: Double) -> String {
        v == 0 ? "Center" : "\(v < 0 ? "L" : "R") \(Int((abs(v) * 100).rounded()))"
    }
}

private struct Readout: View {
    @Environment(Studio.self) private var studio
    var body: some View {
        let held = studio.meters.heldBack
        Text(held > 0 ? "Guarding \(String(format: "%.1f", held)) dB" : (studio.preamp == 0 ? "" : Format.db(studio.preamp)))
            .font(.small).foregroundStyle(held > 0 ? Paint.awningRed : Paint.inkSoft)
    }
}

struct DevicePicker: View {
    @Environment(Studio.self) private var studio
    var body: some View {
        Picker("Output device", selection: Binding(get: { studio.device?.uid ?? "" }, set: { uid in
            studio.devices.first { $0.uid == uid }?.makeDefault()
        })) {
            ForEach(studio.devices) { Label($0.name, systemImage: $0.symbol).tag($0.uid) }
        }
        .labelsHidden()
    }
}

struct SavePresetSheet: View {
    @Environment(Studio.self) private var studio
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Save as preset").font(.sign)
            TextField("Name", text: $name).frame(width: 280).onSubmit(save)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save preset", action: save).keyboardShortcut(.defaultAction).disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
    }
    private func save() {
        studio.savePreset(named: name)
        dismiss()
    }
}

struct HeadphoneSheet: View {
    @Environment(Studio.self) private var studio
    @Environment(\.dismiss) private var dismiss
    @State private var all: [HeadphoneCorrection] = []
    @State private var query = ""
    @State private var chosen: String?
    @State private var problem: String?
    @State private var applying = false

    private var matches: [HeadphoneCorrection] {
        let words = query.lowercased().split(separator: " ")
        guard !words.isEmpty else { return Array(all.prefix(200)) }
        return Array(all.lazy.filter { h in let n = h.name.lowercased(); return words.allSatisfy { n.contains($0) } }.prefix(200))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Find headphone correction").font(.sign)
            Text("Measured corrections from the open AutoEq project. This replaces the current EQ for \(studio.device?.name ?? "this output"); you can undo it.")
                .font(.body13).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField("Search \(all.isEmpty ? "" : "\(all.count.formatted()) ")measurements", text: $query)
            List(matches, selection: $chosen) { h in
                HStack {
                    Text(h.name)
                    Spacer()
                    Text(h.source).font(.small).foregroundStyle(.secondary)
                }.tag(h.id)
            }
            .overlay {
                if let problem { VStack { Text(problem).multilineTextAlignment(.center); Button("Try again") { Task { await load() } } }.padding(30) }
                else if all.isEmpty { ProgressView() }
                else if matches.isEmpty { Text("No match. Try just the model number.").foregroundStyle(.secondary) }
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Use correction") { Task { await apply() } }.keyboardShortcut(.defaultAction).disabled(chosen == nil || applying)
            }
        }
        .padding(20).frame(width: 540, height: 480)
        .task { await load() }
    }

    private func fetch(_ url: URL) async throws -> String {
        let (data, response) = try await URLSession.shared.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return String(decoding: data, as: UTF8.self)
    }
    private func load() async {
        problem = nil
        do { all = HeadphoneCorrection.parseIndex(try await fetch(HeadphoneCorrection.indexURL)) } catch is CancellationError {} catch {
            problem = "Could not load the list. Check your internet connection."
        }
    }
    private func apply() async {
        guard let pick = all.first(where: { $0.id == chosen }), let url = pick.fileURL else { return }
        applying = true
        defer { applying = false }
        do {
            studio.importText(try await fetch(url), named: pick.name)
            dismiss()
        } catch { problem = "Could not download the correction for \(pick.name)." }
    }
}

/// The menu bar panel: the few things you reach for mid-song.
struct QuickPanel: View {
    @Environment(Studio.self) private var studio
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                PowerButton()
                DevicePicker()
            }
            Notices(stacked: true)
            Menu { PresetItems() } label: { Text(studio.profile.presetName ?? "Custom") }.accessibilityLabel("Preset")
            LabeledSlider(name: "Volume", value: studio.volume, range: 0...1, text: Format.percent(studio.volume), reset: studio.volume) { studio.volume = $0 }
            LabeledSlider(name: "Boost", value: studio.profile.boost, range: 0...12, text: Format.db(studio.profile.boost), reset: 0) { v in
                studio.profile.boost = v < 0.2 ? 0 : v
            }
            EffectControls(full: false)
            let playing = studio.apps.filter { $0.isPlaying || !studio.mix(for: $0).isDefault }.prefix(6)
            if !playing.isEmpty {
                Divider()
                ForEach(playing) { AppRow(app: $0, compact: true) }
            }
            Divider()
            HStack {
                Button("Open Bandstand") { openWindow(id: "main"); NSApp.activate() }
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
        }
        .padding(16).frame(width: 340)
        .background(Paint.lawn).foregroundStyle(Paint.ink).tint(Paint.brass)
    }
}

struct SettingsView: View {
    @Environment(Studio.self) private var studio
    @State private var login = false
    var body: some View {
        Form {
            Toggle("Open Bandstand when you log in", isOn: Binding(get: { login }, set: { studio.opensAtLogin = $0; login = studio.opensAtLogin }))
            Toggle("Show live spectrum", isOn: Binding(get: { studio.showSpectrum }, set: { studio.showSpectrum = $0 }))
        }
        .padding(24).frame(width: 380).onAppear { login = studio.opensAtLogin }
    }
}
