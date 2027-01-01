import AppKit
import BandstandCore
import BandstandDSP
import CoreAudio
import Observation
import ServiceManagement

/// Fast-changing readings, kept apart so they do not redraw the whole window.
@MainActor @Observable final class Meters {
    var appPeaks: [String: Double] = [:]
    var heldBack = 0.0  // dB the clip guard is removing
}

/// The app's single source of truth.
@MainActor @Observable final class Studio {
    private(set) var state: SavedState
    private(set) var device: OutputDevice?
    private(set) var devices: [OutputDevice] = []
    private(set) var apps: [AudioApp] = []
    private(set) var status: TapEngine.Status = .off
    private(set) var permission = CapturePermission.state
    private(set) var hardwareVolume: Double?
    private(set) var rivalRunning = false
    /// Everything stays in place but the EQ and effects are lifted out, to compare.
    var hearOriginal = false { didSet { push() } }
    var message: String?
    /// False while the main window is closed, hidden or fully covered, so nothing is drawn for nobody.
    private(set) var windowSeen = true

    /// What the engine is currently playing, also used to draw the curve.
    private(set) var bands: [Band] = []
    private(set) var preamp = 0.0

    let meters = Meters()
    let deck: Deck
    @ObservationIgnored let engine = TapEngine()
    @ObservationIgnored let analyzer: SpectrumAnalyzer
    @ObservationIgnored private var watchers: [PropertyWatch] = []
    @ObservationIgnored private var volumeWatcher: PropertyWatch?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var saveWork: DispatchWorkItem?
    @ObservationIgnored private var undoStack: [EQSettings] = []
    @ObservationIgnored private var redoStack: [EQSettings] = []
    @ObservationIgnored private var lastEdit: (key: String, at: Date) = ("", .distantPast)
    @ObservationIgnored private let rehearsal: Bool
    @ObservationIgnored private var tick = 0

    /// `rehearsal` runs the interface with no audio hardware and saves nothing, for previews.
    init(rehearsal: Bool = false) {
        self.rehearsal = rehearsal
        analyzer = SpectrumAnalyzer(engine: engine.dsp)
        deck = Deck(engine: engine.dsp)
        state = rehearsal ? SavedState() : Self.load()
        for uid in state.profiles.keys { state.profiles[uid]?.holdBass() }  // settings saved before Bass moved the EQ
        refreshDevice()
        refreshApps()
        push()
        guard !rehearsal else { return }

        engine.logsLevels = Self.alternateFile != nil
        engine.onStatus = { [weak self] status in
            MainActor.assumeIsolated {
                self?.status = status
                self?.push()
                if case .failed(let why) = status { self?.message = why + " Your Mac is playing sound normally." }
            }
        }
        watchers = [
            PropertyWatch(.system, kAudioHardwarePropertyDefaultOutputDevice, queue: .main) { [weak self] in MainActor.assumeIsolated { self?.refreshDevice() } },
            PropertyWatch(.system, kAudioHardwarePropertyDevices, queue: .main) { [weak self] in MainActor.assumeIsolated { self?.refreshDevice() } },
            PropertyWatch(.system, kAudioHardwarePropertyProcessObjectList, queue: .main) { [weak self] in MainActor.assumeIsolated { self?.refreshApps() } },
        ]
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 15, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.beat() } }
        engine.setMixes(state.apps)
        syncEngine()
        let args = CommandLine.arguments
        if Self.alternateFile != nil, let i = args.firstIndex(of: "--song"), i + 1 < args.count { openSong(URL(filePath: args[i + 1])) }
    }

    // MARK: Device and power

    var enabled: Bool {
        get { state.enabled }
        set {
            state.enabled = newValue
            save()
            syncEngine()
        }
    }

    var isRunning: Bool { if case .running = status { true } else { false } }
    var isRunningOrRehearsing: Bool { isRunning || rehearsal }
    var sampleRate: Double {
        if case .running(let rate, _) = status { return rate }
        return device?.sampleRate ?? 48000
    }

    private func syncEngine() {
        guard !rehearsal else { return }
        permission = CapturePermission.state
        engine.setMixes(state.apps)
        engine.setRunning(state.enabled && permission == .allowed)
    }

    func askForPermission() {
        if permission == .denied { return CapturePermission.openSettings() }
        CapturePermission.request { [weak self] _ in self?.syncEngine() }
    }

    private func refreshDevice() {
        if rehearsal {  // previews show sample names, never what is on this Mac
            device = .sample
            devices = [.sample]
            permission = .allowed
            status = .running(sampleRate: 48000, latency: 0.011)
            return push()
        }
        devices = OutputDevice.all
        device = OutputDevice.current
        volumeWatcher = nil
        readVolume()
        if let device, device.hasVolume, !rehearsal {
            volumeWatcher = PropertyWatch(device.objectID, OutputDevice.volumeSelector, kAudioObjectPropertyScopeOutput, queue: .main) { [weak self] in
                MainActor.assumeIsolated { self?.readVolume() }
            }
        }
        undoStack = []
        redoStack = []
        push()
    }

    private func readVolume() { hardwareVolume = device.flatMap { $0.hasVolume ? $0.volume : nil } }

    var volume: Double {
        get { hardwareVolume ?? profile.softwareVolume }
        set {
            if hardwareVolume != nil {
                device?.volume = newValue
                hardwareVolume = newValue
            } else {
                profile.softwareVolume = newValue
            }
        }
    }

    // MARK: Sound settings, remembered per output

    var profile: DeviceProfile {
        get { state.profiles[device?.uid ?? ""] ?? DeviceProfile() }
        set {
            var next = newValue
            next.followBass(after: profile)
            state.profiles[device?.uid ?? ""] = next
            push()
            save()
        }
    }

    var eq: EQSettings { profile.eq }

    /// Every tone change goes through here so it can be undone. Rapid changes with one key count as a single step.
    /// `replacing` is for changes that bring a whole new EQ; the Bass effect then takes hold of that one.
    func edit(_ key: String, replacing: Bool = false, _ change: (inout EQSettings) -> Void) {
        var p = profile
        let before = p.ownEQ, shown = p.eq
        change(&p.eq)
        if replacing { p.holdBass(replaced: true) }
        guard p.eq != shown else { return }
        if key != lastEdit.key || Date.now.timeIntervalSince(lastEdit.at) > 0.8 {
            undoStack.append(before)
            if undoStack.count > 100 { undoStack.removeFirst() }
        }
        redoStack = []
        lastEdit = (key, .now)
        p.presetName = allPresets.first { $0.eq == p.ownEQ }?.name
        profile = p
    }

    func undo() { step(&undoStack, &redoStack) }
    func redo() { step(&redoStack, &undoStack) }
    private func step(_ from: inout [EQSettings], _ to: inout [EQSettings]) {
        guard let eq = from.popLast() else { return NSSound.beep() }
        to.append(profile.ownEQ)
        lastEdit = ("", .distantPast)
        var p = profile
        p.eq = eq
        p.holdBass(replaced: true)
        p.presetName = allPresets.first { $0.eq == eq }?.name
        profile = p
    }

    /// Turns whatever is playing into free bands with the same sound.
    func convertToParametric() {
        let current = profile.ownEQ.bands(sampleRate: sampleRate).filter { !$0.type.hasGain || abs($0.gain) > 0.05 }
        edit("convert") {
            $0.parametric = current
            $0.mode = .parametric
        }
        var p = profile
        p.holdBass()
        profile = p
    }

    /// Flat means flat, so the Bass effect lets go too.
    func flatten() {
        profile.stage.bassOn = false
        edit("flat") {
            switch $0.mode {
            case .simple: ($0.bass, $0.mid, $0.treble) = (0, 0, 0)
            case .graphic: $0.graphicGains = $0.graphicGains.map { _ in 0 }
            case .parametric: $0.parametric = []
            }
        }
    }

    // MARK: Presets

    var allPresets: [Preset] { Preset.builtIn + state.presets }

    func use(_ preset: Preset) {
        edit("preset " + preset.name, replacing: true) { $0 = preset.eq }
        profile.presetName = preset.name
    }

    func savePreset(named name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        guard !Preset.builtIn.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            message = "“\(name)” is a built-in preset. Choose another name."
            return
        }
        state.presets.removeAll { $0.name == name }
        state.presets.append(Preset(name: name, eq: eq))
        state.presets.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        profile.presetName = name
    }

    func deletePreset(_ preset: Preset) {
        state.presets.removeAll { $0.name == preset.name }
        if profile.presetName == preset.name { profile.presetName = nil }
        save()
    }

    func importText(_ text: String, named name: String?) {
        do {
            let parsed = try EQText.parse(text)
            edit("import", replacing: true) { $0 = parsed }
            profile.presetName = name
        } catch { message = error.localizedDescription }
    }

    // MARK: Songs

    func openSong(_ url: URL) {
        do {
            try deck.open(url)
            if !state.enabled { enabled = true }
            deck.play()
        } catch { message = "Could not open \(url.lastPathComponent). \(error.localizedDescription)" }
    }

    func saveSlowedSong(to url: URL) {
        guard let source = deck.url else { return }
        let profile = profile
        deck.exporting = 0
        Task.detached(priority: .userInitiated) { [deck] in
            let result = Result {
                try SongRenderer.render(source, to: url, profile: profile) { p in Task { @MainActor in if deck.exporting != nil { deck.exporting = p } } }
            }
            await MainActor.run {
                deck.exporting = nil
                switch result {
                case .success: NSWorkspace.shared.activateFileViewerSelecting([url])
                case .failure(let e): self.message = "Could not save the song. \(e.localizedDescription)"
                }
            }
        }
    }

    // MARK: Apps

    func mix(for app: AudioApp) -> AppMix { state.apps[app.id] ?? AppMix() }
    func setMix(_ mix: AppMix, for app: AudioApp) {
        state.apps[app.id] = mix.isDefault ? nil : mix
        engine.setMixes(state.apps)
        save()
    }

    private func refreshApps() {
        if rehearsal {
            apps = AudioApp.samples
        } else {
            // Asking every audio process about itself takes a few milliseconds, so keep it off the main thread.
            engine.queue.async { [weak self] in
                let now = AudioApp.running()
                DispatchQueue.main.async { MainActor.assumeIsolated { if let self, now != self.apps { self.apps = now } } }
            }
        }
        guard tick % 150 == 0 || rivalRunning else { return }  // reading every app's name is slow
        let rival = NSWorkspace.shared.runningApplications.contains { $0.localizedName == "eqMac" }
        if rival != rivalRunning { rivalRunning = rival }
    }

    func quitRival() {
        NSWorkspace.shared.runningApplications.filter { $0.localizedName == "eqMac" }.forEach { $0.terminate() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.refreshApps() }
    }

    // MARK: Engine

    private func push() {
        let rate = sampleRate, p = profile
        bands = p.eq.bands(sampleRate: rate)
        preamp = p.preamp(for: bands, sampleRate: rate)
        var output = p.boost
        if hardwareVolume == nil { output += p.softwareVolume > 0 ? 40 * log10(p.softwareVolume) : -140 }
        var g = p.globals(preamp: preamp, output: output, original: hearOriginal)
        let raw = bands.map(\.dsp)
        bs_engine_set_params(engine.dsp, raw, Int32(raw.count), &g)
        if !rehearsal { deck.follow(sampleRate: rate, speed: hearOriginal ? 1 : p.stage.activeSpeed) }
    }

    private func beat() {
        tick += 1
        deck.refresh()
        let seen = NSApp.windows.contains { $0.identifier?.rawValue.hasPrefix("main") == true && $0.isVisible && $0.occlusionState.contains(.visible) }
        if seen != windowSeen { windowSeen = seen }
        if tick % 30 == 0 {
            refreshApps()  // playing/paused is not announced by the system
            if permission != .allowed && CapturePermission.state != permission { syncEngine() }
        }
        guard isRunning else {
            if !meters.appPeaks.isEmpty { meters.appPeaks = [:] }
            if meters.heldBack != 0 { meters.heldBack = 0 }
            return
        }
        let held = -20 * log10(max(0.001, Double(bs_engine_take_limiter_gain(engine.dsp))))
        let shown = held < 0.1 ? 0 : max(held, meters.heldBack * 0.85)
        if abs(shown - meters.heldBack) > 0.05 || (shown == 0) != (meters.heldBack == 0) { meters.heldBack = shown }
        if windowSeen, tick % 2 == 0 {
            engine.queue.async { [engine] in
                let order = engine.sourceOrderOnQueue()
                let peaks = order.enumerated().map { (id: $1, peak: Double(bs_engine_take_source_peak(engine.dsp, Int32($0)))) }
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        self?.meters.appPeaks = Dictionary(peaks.compactMap { p in p.id.map { ($0, p.peak) } }, uniquingKeysWith: max)
                    }
                }
            }
        }
    }

    // MARK: Settings and saving

    var showSpectrum: Bool {
        get { state.showSpectrum }
        set { state.showSpectrum = newValue; save() }
    }

    var opensAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do { try newValue ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister() } catch {
                message = "Could not change the login item: \(error.localizedDescription)"
            }
        }
    }

    /// `--state <file>` runs with separate settings and logs test-tone levels.
    private static let alternateFile: URL? = {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--state"), i + 1 < args.count else { return nil }
        return URL(filePath: args[i + 1])
    }()
    private static let file = alternateFile ?? URL.applicationSupportDirectory.appending(path: "Bandstand/state.json")

    private static func load() -> SavedState {
        guard let data = try? Data(contentsOf: file) else { return SavedState() }
        if let state = try? JSONDecoder().decode(SavedState.self, from: data) { return state }
        // Keep an unreadable file rather than overwriting someone's presets.
        try? FileManager.default.moveItem(at: file, to: file.deletingPathExtension().appendingPathExtension("unreadable-\(Int(Date.now.timeIntervalSince1970)).json"))
        return SavedState()
    }

    private func save() {
        guard !rehearsal else { return }
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.saveNow() } }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    func saveNow() {
        guard !rehearsal else { return }
        do {
            try FileManager.default.createDirectory(at: Self.file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(state).write(to: Self.file, options: .atomic)
        } catch { message = "Could not save your settings: \(error.localizedDescription)" }
    }

    func shutDown() {
        saveNow()
        engine.shutDown()
    }
}
