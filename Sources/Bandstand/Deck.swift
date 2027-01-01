import BandstandCore
import BandstandDSP
import Foundation
import Observation

/// Plays one song through the engine. A background queue decodes ahead; the audio thread takes what it needs.
@MainActor @Observable final class Deck {
    private(set) var url: URL?
    private(set) var duration = 0.0
    private(set) var position = 0.0
    private(set) var isPlaying = false
    var exporting: Double?

    var title: String { url?.deletingPathExtension().lastPathComponent ?? "" }

    @ObservationIgnored private let feeder: Feeder
    @ObservationIgnored private var settings = (rate: 48000.0, speed: 1.0)

    init(engine: OpaquePointer) { feeder = Feeder(engine: engine) }

    func open(_ url: URL) throws {
        let reader = try SongReader(url)
        self.url = url
        duration = reader.duration
        position = 0
        feeder.load(reader, rate: settings.rate, speed: settings.speed)
    }

    func play() {
        guard url != nil else { return }
        if position >= duration - 0.05 { seek(to: 0) }
        isPlaying = true
        feeder.setPlaying(true)
    }
    func pause() {
        isPlaying = false
        feeder.setPlaying(false)
    }
    func close() {
        pause()
        feeder.unload()
        url = nil
    }
    func seek(to seconds: Double) {
        position = seconds
        feeder.seek(seconds)
    }
    func follow(sampleRate: Double, speed: Double) {
        guard settings != (sampleRate, speed) else { return }
        settings = (sampleRate, speed)
        feeder.retune(rate: sampleRate, speed: speed)
    }

    func refresh() {
        guard url != nil, isPlaying else { return }
        let now = feeder.status()
        if now.finished { pause(); position = duration } else if abs(now.position - position) > 0.1 { position = now.position }
    }
}

/// All file work happens on its own queue.
private final class Feeder {
    private let engine: OpaquePointer
    private let queue = DispatchQueue(label: "app.bandstand.deck", qos: .userInitiated)
    private var reader: SongReader?
    private var timer: DispatchSourceTimer?
    private var rate = 48000.0, speed = 1.0
    private var readTo = 0.0  // seconds into the song decoded so far
    private var ended = false
    private var chunk: [Float] = []

    init(engine: OpaquePointer) { self.engine = engine }

    func load(_ reader: SongReader, rate: Double, speed: Double) {
        queue.async { [self] in
            (self.reader, self.rate, self.speed) = (reader, rate, speed)
            restart(at: 0)
        }
    }
    func unload() {
        queue.async { [self] in
            reader = nil
            timer?.cancel()
            timer = nil
            bs_engine_deck_flush(engine)
        }
    }
    func setPlaying(_ on: Bool) {
        queue.async { [self] in
            bs_engine_deck_set_playing(engine, on)
            timer?.cancel()
            timer = nil
            guard on else { return }
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now(), repeating: .milliseconds(40))
            t.setEventHandler { [weak self] in self?.fill() }
            t.resume()
            timer = t
        }
    }
    func seek(_ seconds: Double) { queue.async { [self] in restart(at: seconds) } }
    func retune(rate: Double, speed: Double) {
        queue.async { [self] in
            let here = heard
            (self.rate, self.speed) = (rate, speed)
            restart(at: here)
        }
    }
    func status() -> (position: Double, finished: Bool) {
        queue.sync { (heard, ended && bs_engine_deck_buffered(engine) == 0) }
    }

    private var heard: Double { max(0, readTo - Double(bs_engine_deck_buffered(engine)) / rate * speed) }

    private func restart(at seconds: Double) {
        guard let reader else { return }
        bs_engine_deck_flush(engine)
        do { try reader.configure(outputRate: rate, speed: speed) } catch { ended = true; return }
        reader.seek(to: seconds)
        readTo = seconds
        ended = false
        fill()
    }

    /// Keeps a quarter second ready.
    private func fill() {
        guard let reader, !ended else { return }
        while Int(bs_engine_deck_buffered(engine)) < Int(rate / 4) {
            let want = 4096
            guard let n = try? reader.read(want, into: &chunk) else { ended = true; return }
            let wrote = Int(bs_engine_deck_write(engine, chunk, Int32(n)))
            readTo += Double(wrote) / rate * speed
            if wrote < n {  // no space while the last flush is still fading; pick up exactly here next time
                reader.seek(to: readTo)
                return
            }
            if n < want { ended = true; return }
        }
    }
}
