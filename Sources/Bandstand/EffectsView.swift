import BandstandCore
import SwiftUI
import UniformTypeIdentifiers

/// Rooms, slowing, and the song they work best on.
struct EffectsView: View {
    @Environment(Studio.self) private var studio
    @State private var opening = false

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("Effects").font(.sign).frame(height: 20)
            EffectControls(full: true)
            Divider()
            if studio.deck.url == nil { empty } else { SongPlayer(open: { opening = true }) }
        }
        .fileImporter(isPresented: $opening, allowedContentTypes: [.audio]) { result in
            if case .success(let url) = result { studio.openSong(url) }
        }
    }

    private var empty: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("Live sound gets the deeper pitch. Open a song to truly slow it down.")
                .font(.small).foregroundStyle(Paint.inkSoft).fixedSize(horizontal: false, vertical: true)
            Button("Open a song") { opening = true }.controlSize(.small)
        }
    }
}

/// Bass, Reverb, Room, 3D and Slowed: five separate effects, each with its own switch and settings.
struct EffectControls: View {
    @Environment(Studio.self) private var studio
    /// The menu bar panel shows one line per effect; the window shows everything.
    var full: Bool

    var body: some View {
        let s = studio.profile.stage
        row { toggle("Bass", \.bassOn, "Deeper, fuller bass. Also moves the EQ’s bass: 100% is +12 dB. Switch it off and your own setting returns.") } control: {
            slider("Bass amount", s.bassAmount, 0...1, Format.percent(s.bassAmount), on: s.bassOn) { $0.bassAmount = $1 }
        }
        row { toggle("Reverb", \.reverbOn, "An echo tail that lingers after each sound") } control: {
            slider("Reverb amount", s.reverbAmount, 0...1, Format.percent(s.reverbAmount), on: s.reverbOn) { $0.reverbAmount = $1 }
        }
        if full {
            row { label("Length", s.reverbOn) } control: {
                slider("Reverb length", s.reverbLength, Stage.lengthRange, String(format: "%.1f s", s.reverbLength), on: s.reverbOn) {
                    $0.reverbLength = ($1 * 10).rounded() / 10
                }
            }
        }
        row { toggle("Room", \.roomOn, "The feel of a real space around the sound") } control: {
            Picker("Room size", selection: Binding(get: { s.room }, set: { studio.profile.stage.room = $0 })) {
                ForEach(Room.choices) { Text($0.title).tag($0) }
            }
            .labelsHidden().disabled(!s.roomOn)
        }
        if full {
            row { label("Amount", s.roomOn) } control: {
                slider("Room amount", s.roomAmount, 0...1, Format.percent(s.roomAmount), on: s.roomOn) { $0.roomAmount = $1 }
            }
        }
        row { toggle("3D", \.surroundOn, "Makes sound seem to come from around you. Best on headphones.") } control: {
            slider("3D amount", s.surroundAmount, 0...1, Format.percent(s.surroundAmount), on: s.surroundOn) { $0.surroundAmount = $1 }
        }
        row { toggle("Slowed", \.slowedOn, "Slows songs you open here. Live sound can’t wait, so it gets the deeper pitch at normal tempo.") } control: {
            slider("Speed", s.speed, Stage.speedRange, Format.percent(s.speed), on: s.slowedOn) { $0.speed = ($1 * 100).rounded() / 100 }
        }
    }

    private func row(@ViewBuilder _ lead: () -> some View, @ViewBuilder control: () -> some View) -> some View {
        HStack(spacing: 10) {
            lead().frame(width: 104, alignment: .leading)
            control()
        }
        .frame(height: 20)
    }
    private func toggle(_ name: String, _ path: WritableKeyPath<Stage, Bool>, _ help: String) -> some View {
        HStack(spacing: 0) {
            Text(name).font(.body13).frame(width: 58, alignment: .leading).accessibilityHidden(true)
            Toggle(name, isOn: Binding(get: { studio.profile.stage[keyPath: path] }, set: { studio.profile.stage[keyPath: path] = $0 }))
                .labelsHidden().toggleStyle(.switch).controlSize(.mini)
        }
        .help(help)
    }
    private func label(_ name: String, _ on: Bool) -> some View {
        Text(name).font(.body13).foregroundStyle(Paint.inkSoft).opacity(on ? 1 : 0.5)
    }
    private func slider(_ name: String, _ value: Double, _ range: ClosedRange<Double>, _ text: String, on: Bool,
                        _ set: @escaping (inout Stage, Double) -> Void) -> some View {
        HStack(spacing: 10) {
            Slider(value: Binding(get: { value }, set: { v in
                var stage = studio.profile.stage
                set(&stage, v)
                if stage != studio.profile.stage { studio.profile.stage = stage }
            }), in: range) { Text(name) }.labelsHidden().controlSize(.small)
            Text(text).font(.value).foregroundStyle(Paint.inkSoft).frame(width: 40, alignment: .trailing)
        }
        .disabled(!on).opacity(on ? 1 : 0.4)
    }
}

private struct SongPlayer: View {
    @Environment(Studio.self) private var studio
    var open: () -> Void
    @State private var scrub: Double?

    var body: some View {
        let deck = studio.deck, speed = studio.profile.stage.activeSpeed
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 9) {
                Button { deck.isPlaying ? deck.pause() : deck.play() } label: {
                    Image(systemName: deck.isPlaying ? "pause.fill" : "play.fill").frame(width: 16, height: 16)
                }
                .buttonStyle(.plain).disabled(!studio.isRunning).accessibilityLabel(deck.isPlaying ? "Pause" : "Play")
                Text(deck.title).font(.body13).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                Button { deck.close() } label: { Image(systemName: "xmark") }.buttonStyle(.plain).foregroundStyle(Paint.inkSoft)
                    .accessibilityLabel("Close song").help("Close song")
            }
            HStack(spacing: 8) {
                Slider(value: Binding(get: { scrub ?? deck.position }, set: { scrub = $0 }), in: 0...max(1, deck.duration)) { Text("Position") } onEditingChanged: { editing in
                    if !editing, let s = scrub { deck.seek(to: s); scrub = nil }
                }
                .labelsHidden().controlSize(.small)
                Text("\(time((scrub ?? deck.position) / speed)) of \(time(deck.duration / speed))").font(.small).foregroundStyle(Paint.inkSoft).fixedSize()
            }
            HStack {
                Button("Open another", action: open)
                if let done = deck.exporting {
                    ProgressView(value: done).frame(maxWidth: .infinity)
                } else {
                    Button("Save this version", action: save).help("Saves a new file with the EQ, room and speed built in. The original stays as it is.")
                }
            }
            .controlSize(.small)
        }
    }

    private func time(_ s: Double) -> String { String(format: "%d:%02d", Int(s) / 60, Int(s) % 60) }

    private func save() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Audio, .wav]
        let stage = studio.profile.stage
        let effects = [stage.slowedOn ? "slowed" : nil, stage.activeReverb > 0 ? "reverb" : nil,
                       stage.activeRoom != .none ? stage.room.title.lowercased() : nil,
                       stage.activeSurround > 0 ? "3D" : nil].compactMap { $0 }
        panel.nameFieldStringValue = studio.deck.title + " (\(effects.isEmpty ? "Bandstand" : effects.joined(separator: " + ")))"
        panel.begin { if $0 == .OK, let url = panel.url { studio.saveSlowedSong(to: url) } }
    }
}
