import AppKit
import BandstandCore
import BandstandDSP
import CoreAudio
import os

/// Captures everything headed for the current output, runs it through the engine, and plays it on that same output.
///
/// The original sound is muted only while Bandstand is actually reading it, so if this process stops for any
/// reason macOS restores normal playback by itself. All methods run on `queue`.
final class TapEngine {
    static let aggregatePrefix = "app.bandstand.output."

    enum Status: Equatable {
        case off, running(sampleRate: Double, latency: Double), failed(String)
    }

    let dsp: OpaquePointer = bs_engine_create(48000)
    let queue = DispatchQueue(label: "app.bandstand.audio", qos: .userInitiated)
    var onStatus: (Status) -> Void = { _ in }
    private let log = Logger(subsystem: "app.bandstand", category: "audio")

    private struct Tap {
        var id: AudioObjectID
        var description: CATapDescription
        var app: String?  // nil = everything else
    }

    private var wanted = false
    private var mixes: [String: AppMix] = [:]
    private var taps: [Tap] = []
    private var aggregate = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var device: OutputDevice?
    private var systemWatchers: [PropertyWatch] = []
    private var deviceWatchers: [PropertyWatch] = []
    private var watchdog: DispatchSourceTimer?
    private var lastFrames: UInt64 = 0
    private var stalls = 0
    private var restarts = 0
    private var pendingRestart: DispatchWorkItem?

    init() {
        systemWatchers = [
            PropertyWatch(.system, kAudioHardwarePropertyDefaultOutputDevice, queue: queue) { [weak self] in self?.scheduleRestart(after: 0.15) },
            PropertyWatch(.system, kAudioHardwarePropertyProcessObjectList, queue: queue) { [weak self] in self?.refreshProcesses() },
            PropertyWatch(.system, kAudioHardwarePropertyServiceRestarted, queue: queue) { [weak self] in self?.scheduleRestart(after: 1) },
        ]
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { [weak self] _ in
            self?.queue.async { self?.scheduleRestart(after: 1) }
        }
    }

    // MARK: Control

    func setRunning(_ on: Bool) {
        queue.async { [self] in
            guard on != wanted else { return }
            wanted = on
            restarts = 0
            on ? restart() : { stop(); report(.off) }()
        }
    }

    func setMixes(_ new: [String: AppMix]) {
        queue.async { [self] in
            mixes = new
            guard wanted else { return }
            let tapped = Set(taps.compactMap(\.app))
            let running = Set(runningApps().map(\.id))
            // A tap, once made, is kept until the next restart, so moving a slider never interrupts playback twice.
            if new.contains(where: { !$0.value.isDefault && running.contains($0.key) && !tapped.contains($0.key) }) {
                scheduleRestart(after: 0.05)
            } else {
                pushMixes()
            }
        }
    }

    func shutDown() {
        queue.sync {
            wanted = false
            stop()
        }
    }

    /// App id for each engine source, for meters. Call on `queue`.
    func sourceOrderOnQueue() -> [String?] { taps.map(\.app) }

    // MARK: Lifecycle

    private func scheduleRestart(after delay: Double) {
        guard wanted else { return }
        pendingRestart?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.restart() }
        pendingRestart = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func restart() {
        stop()
        guard wanted else { return }
        do {
            try start()
            startWatchdog()
        } catch {
            log.error("start failed: \(error.localizedDescription, privacy: .public)")
            stop()
            retryOrFail(error.localizedDescription)
        }
    }

    private func retryOrFail(_ message: String) {
        restarts += 1
        if restarts <= 4 {
            scheduleRestart(after: Double(restarts) * 0.5)
        } else {
            // Give up cleanly: with no tap, the Mac plays sound normally.
            wanted = false
            report(.failed(message))
        }
    }

    private func start() throws {
        guard let device = OutputDevice.current else { throw AudioError(step: "Finding an output device", status: -1) }
        self.device = device

        var me = AudioObjectID(kAudioObjectUnknown), pid = getpid()
        var address = AudioObjectID.address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        try check(AudioObjectGetPropertyData(.system, &address, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &me), "Identifying Bandstand to the audio system")
        // Without excluding ourselves, our own output would loop back in.
        guard me != kAudioObjectUnknown else { throw AudioError(step: "Identifying Bandstand to the audio system", status: -1) }

        let custom = runningApps().filter { !(mixes[$0.id]?.isDefault ?? true) }.prefix(Int(BS_MAX_SOURCES) - 1)
        let everythingElse = CATapDescription(excludingProcesses: [me] + custom.flatMap(\.processes), deviceUID: device.uid, stream: 0)
        try addTap(everythingElse, app: nil)
        for app in custom {
            try addTap(CATapDescription(processes: app.processes, deviceUID: device.uid, stream: 0), app: app.id)
        }

        let spec: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Bandstand",
            kAudioAggregateDeviceUIDKey: Self.aggregatePrefix + UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: device.uid,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: device.uid]],
            kAudioAggregateDeviceTapListKey: taps.map {
                [kAudioSubTapUIDKey: $0.description.uuid.uuidString, kAudioSubTapDriftCompensationKey: true] as [String: Any]
            },
        ]
        try check(AudioHardwareCreateAggregateDevice(spec as CFDictionary, &aggregate), "Creating the output path")

        // The aggregate is assembled asynchronously; wait until every tap shows up as an input stream.
        var inputs: [AudioObjectID] = []
        for _ in 0..<100 {
            inputs = aggregate.list(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput, of: AudioObjectID.self)
            let outputs = aggregate.list(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput, of: AudioObjectID.self)
            if inputs.count >= taps.count && !outputs.isEmpty { break }
            usleep(10_000)
        }
        guard inputs.count >= taps.count else { throw AudioError(step: "Connecting to system audio", status: -1) }

        let rate = aggregate.value(kAudioDevicePropertyNominalSampleRate, default: device.sampleRate)
        bs_engine_reset(dsp, rate)
        let stereo = device.objectID.list(kAudioDevicePropertyPreferredChannelsForStereo, kAudioObjectPropertyScopeOutput, of: UInt32.self)
        let left = stereo.count == 2 ? Int32(stereo[0]) - 1 : 0, right = stereo.count == 2 ? Int32(stereo[1]) - 1 : 1
        // The device's own inputs, if any, come first. Taps follow.
        let firstTap = inputs.count - taps.count
        bs_engine_configure_io(dsp, Int32(firstTap), Int32(taps.count), max(0, left), max(0, right))
        pushMixes()
        bs_engine_set_audible(dsp, true)

        try check(AudioDeviceCreateIOProcID(aggregate, bs_engine_io_proc, UnsafeMutableRawPointer(dsp), &procID), "Preparing playback")
        if firstTap > 0 { ignoreInputs(firstTap, of: inputs.count) }
        try check(AudioDeviceStart(aggregate, procID), "Starting playback")

        deviceWatchers = [
            PropertyWatch(device.objectID, kAudioDevicePropertyNominalSampleRate, queue: queue) { [weak self] in self?.rateChanged() },
            PropertyWatch(device.objectID, kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeOutput, queue: queue) { [weak self] in self?.scheduleRestart(after: 0.3) },
            PropertyWatch(device.objectID, kAudioDevicePropertyDeviceIsAlive, queue: queue) { [weak self] in self?.scheduleRestart(after: 0.3) },
        ]
        let buffer = Double(aggregate.value(kAudioDevicePropertyBufferFrameSize, default: UInt32(512)))
        let latency = (Double(bs_engine_latency_frames(dsp)) + buffer) / rate
        log.info("running at \(rate, privacy: .public) Hz with \(self.taps.count, privacy: .public) tap(s)")
        report(.running(sampleRate: rate, latency: latency))
    }

    /// Never open a microphone that happens to share a device with the speakers.
    private func ignoreInputs(_ count: Int, of total: Int) {
        guard let procID else { return }
        let bytes = MemoryLayout<AudioHardwareIOProcStreamUsage>.size + (total - 1) * MemoryLayout<UInt32>.size
        let raw = UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: 8)
        defer { raw.deallocate() }
        let usage = raw.bindMemory(to: AudioHardwareIOProcStreamUsage.self, capacity: 1)
        usage.pointee.mIOProc = unsafeBitCast(procID, to: UnsafeMutableRawPointer.self)
        usage.pointee.mNumberStreams = UInt32(total)
        let flags = (raw + MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mStreamIsOn)!).assumingMemoryBound(to: UInt32.self)
        for i in 0..<total { flags[i] = i < count ? 0 : 1 }
        var a = AudioObjectID.address(kAudioDevicePropertyIOProcStreamUsage, kAudioObjectPropertyScopeInput)
        AudioObjectSetPropertyData(aggregate, &a, 0, nil, UInt32(bytes), raw)
    }

    private func addTap(_ description: CATapDescription, app: String?) throws {
        description.name = "Bandstand"
        description.uuid = UUID()
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped
        var id = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateProcessTap(description, &id), "Listening to system audio")
        taps.append(Tap(id: id, description: description, app: app))
    }

    private func stop() {
        pendingRestart?.cancel()
        watchdog?.cancel()
        watchdog = nil
        deviceWatchers = []
        if aggregate != kAudioObjectUnknown {
            if let procID {
                bs_engine_set_audible(dsp, false)
                usleep(40_000)  // let the fade finish
                AudioDeviceStop(aggregate, procID)
                AudioDeviceDestroyIOProcID(aggregate, procID)
            }
            AudioHardwareDestroyAggregateDevice(aggregate)
        }
        procID = nil
        aggregate = kAudioObjectUnknown
        for tap in taps { AudioHardwareDestroyProcessTap(tap.id) }
        taps = []
    }

    private func rateChanged() {
        guard let device, aggregate != kAudioObjectUnknown else { return }
        scheduleRestart(after: 0.2)
        log.info("output rate is now \(device.sampleRate, privacy: .public)")
    }

    // MARK: Keeping up with apps

    private func runningApps() -> [AudioApp] { AudioApp.running(customized: Set(mixes.keys)) }

    private func pushMixes() {
        for (i, tap) in taps.enumerated() {
            let mix = tap.app.flatMap { mixes[$0] } ?? AppMix()
            bs_engine_set_source(dsp, Int32(i), Float(mix.gain), mix.bypassEQ)
        }
    }

    /// Browsers start and stop helper processes constantly; retarget the live taps rather than rebuilding.
    private func refreshProcesses() {
        guard wanted, !taps.isEmpty else { return }
        let apps = runningApps()
        let tapped = Set(taps.compactMap(\.app))
        if apps.contains(where: { !(mixes[$0.id]?.isDefault ?? true) && !tapped.contains($0.id) }) {
            return scheduleRestart(after: 0.1)
        }
        guard !tapped.isEmpty else { return }
        let byID = Dictionary(uniqueKeysWithValues: apps.map { ($0.id, $0.processes) })
        let custom = taps.compactMap(\.app).flatMap { byID[$0] ?? [] }
        for tap in taps {
            let next: [AudioObjectID]
            if let app = tap.app {
                next = byID[app] ?? []
            } else {
                let me = tap.description.processes.first
                next = (me.map { [$0] } ?? []) + custom
            }
            guard next != tap.description.processes else { continue }
            tap.description.processes = next
            if tap.id.set(kAudioTapPropertyDescription, to: Unmanaged.passUnretained(tap.description)) != noErr {
                return scheduleRestart(after: 0.1)
            }
        }
    }

    private func startWatchdog() {
        lastFrames = bs_engine_rendered_frames(dsp)
        stalls = 0
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let frames = bs_engine_rendered_frames(dsp)
            if frames != lastFrames {
                if stalls == 0 { restarts = 0 }
                stalls = 0
            } else {
                stalls += 1
                if stalls >= 3 {
                    log.error("audio stalled")
                    stop()
                    retryOrFail("The output device stopped responding.")
                }
            }
            lastFrames = frames
            if logsLevels { logLevels() }
        }
        timer.resume()
        watchdog = timer
    }

    /// Developer aid: how loud a 1 kHz test tone is before and after processing, and at 850 Hz once slowed to 85%.
    var logsLevels = false
    private func logLevels() {
        let rate = aggregate.value(kAudioDevicePropertyNominalSampleRate, default: Float64(48000))
        func tone(_ processed: Bool, _ hz: Double = 1000) -> Double {
            var x = [Float](repeating: 0, count: 9600)
            bs_engine_copy_recent(dsp, processed, &x, 9600)
            var re = 0.0, im = 0.0
            for (i, v) in x.enumerated() {
                let w = 1 - cos(2 * .pi * Double(i) / 9600), p = 2 * .pi * hz * Double(i) / rate
                re += w * Double(v) * cos(p)
                im += w * Double(v) * sin(p)
            }
            return 20 * log10(max(1e-7, 2 * (re * re + im * im).squareRoot() / 9600))
        }
        log.info("tone in \(tone(false), format: .fixed(precision: 2), privacy: .public) out \(tone(true), format: .fixed(precision: 2), privacy: .public) dB, 850 Hz out \(tone(true, 850), format: .fixed(precision: 2), privacy: .public) dB, \(self.taps.count, privacy: .public) tap(s)")
    }

    private func report(_ status: Status) {
        DispatchQueue.main.async { self.onStatus(status) }
    }
}
