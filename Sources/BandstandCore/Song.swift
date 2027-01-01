import AudioToolbox
import AVFoundation
import BandstandDSP
import Foundation

public struct SongError: LocalizedError {
    public var errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

/// Reads any audio file macOS can decode as stereo at `outputRate`, slowed the way a tape slows: tempo and
/// pitch fall together. Asking the converter for proportionally more samples does exactly that.
public final class SongReader {
    private var file: ExtAudioFileRef?
    private let channels: Int
    private let fileRate: Double
    private let frames: Int64
    private var scratch: [Float] = []

    public var duration: Double { Double(frames) / fileRate }

    public init(_ url: URL) throws {
        var ref: ExtAudioFileRef?
        guard ExtAudioFileOpenURL(url as CFURL, &ref) == noErr, let ref else {
            throw SongError("It may be protected or not an audio file.")
        }
        file = ref
        var format = AudioStreamBasicDescription(), size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var length: Int64 = 0, lengthSize = UInt32(MemoryLayout<Int64>.size)
        let ok = ExtAudioFileGetProperty(ref, kExtAudioFileProperty_FileDataFormat, &size, &format) == noErr
            && ExtAudioFileGetProperty(ref, kExtAudioFileProperty_FileLengthFrames, &lengthSize, &length) == noErr
        channels = min(2, Int(format.mChannelsPerFrame))
        fileRate = format.mSampleRate
        frames = length
        guard ok, channels > 0, fileRate > 0, length > 0 else {
            ExtAudioFileDispose(ref)
            file = nil
            throw SongError("It has no readable audio.")
        }
    }
    deinit { if let file { ExtAudioFileDispose(file) } }

    public func configure(outputRate: Double, speed: Double) throws {
        let bytes = UInt32(4 * channels)
        var client = AudioStreamBasicDescription(
            mSampleRate: outputRate / speed, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagsNativeFloatPacked,
            mBytesPerPacket: bytes, mFramesPerPacket: 1, mBytesPerFrame: bytes, mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 32, mReserved: 0)
        guard ExtAudioFileSetProperty(file!, kExtAudioFileProperty_ClientDataFormat, UInt32(MemoryLayout.size(ofValue: client)), &client) == noErr
        else { throw SongError("Its format is not supported.") }
    }

    public func seek(to seconds: Double) {
        ExtAudioFileSeek(file!, Int64((seconds * fileRate).clamped(to: 0...Double(frames))))
    }

    /// Fills `out` with interleaved stereo. Fewer frames than asked means the end was reached.
    public func read(_ count: Int, into out: inout [Float]) throws -> Int {
        if out.count < count * 2 { out = [Float](repeating: 0, count: count * 2) }
        if scratch.count < count * channels { scratch = [Float](repeating: 0, count: count * channels) }
        var got = 0
        while got < count {
            var n = UInt32(count - got)
            let status = scratch.withUnsafeMutableBytes { raw -> OSStatus in
                var list = AudioBufferList(mNumberBuffers: 1, mBuffers: .init(
                    mNumberChannels: UInt32(channels), mDataByteSize: n * UInt32(4 * channels), mData: raw.baseAddress))
                return ExtAudioFileRead(file!, &n, &list)
            }
            guard status == noErr else { throw SongError("Part of the file could not be read.") }
            if n == 0 { break }
            for i in 0..<Int(n) {
                out[(got + i) * 2] = scratch[i * channels]
                out[(got + i) * 2 + 1] = scratch[i * channels + channels - 1]
            }
            got += Int(n)
        }
        return got
    }
}

/// Writes a new file with the current EQ, room and speed baked in. The original is never touched.
public enum SongRenderer {
    public static func render(_ source: URL, to target: URL, profile: DeviceProfile, progress: (Double) -> Void = { _ in }) throws {
        guard source.standardizedFileURL.resolvingSymlinksInPath() != target.standardizedFileURL.resolvingSymlinksInPath() else {
            throw SongError("Choose a different name so the original is kept.")
        }
        let rate = 44100.0, speed = profile.stage.activeSpeed
        let song = try SongReader(source)
        try song.configure(outputRate: rate, speed: speed)

        let engine = bs_engine_create(rate)
        defer { bs_engine_destroy(engine) }
        let bands = profile.eq.bands(sampleRate: rate), raw = bands.map(\.dsp)
        // Files leave no room above full scale, so the clip guard is always on, and listening volume is left out.
        var baked = profile
        baked.clipGuard = true
        baked.stage.slowedOn = false  // the reader slows it; the live pitch effect must not do so again
        var g = baked.globals(preamp: baked.preamp(for: bands, sampleRate: rate), output: 0)
        bs_engine_set_params(engine, raw, Int32(raw.count), &g)
        bs_engine_reset(engine, rate)

        let part = target.deletingLastPathComponent().appending(path: ".\(UUID().uuidString).\(target.pathExtension)")
        defer { try? FileManager.default.removeItem(at: part) }
        let wav = target.pathExtension.lowercased() == "wav"
        let settings: [String: Any] = wav
            ? [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 24,
               AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]
            : [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 256_000]
        var output: AVAudioFile? = try AVAudioFile(forWriting: part, settings: settings)

        let chunk = 8192, buffer = AVAudioPCMBuffer(pcmFormat: output!.processingFormat, frameCapacity: AVAudioFrameCount(chunk))!
        var input: [Float] = [], done = 0
        let expected = song.duration / speed * rate
        var tail = Int(rate * (max(0.05, profile.stage.ringOut)))
        while true {
            var n = try song.read(chunk, into: &input)
            if n < chunk {  // let the room ring out
                let extra = min(tail, chunk - n)
                for i in (n * 2)..<((n + extra) * 2) { input[i] = 0 }
                n += extra
                tail -= extra
            }
            if n == 0 { break }
            input.withUnsafeBufferPointer {
                bs_engine_process(engine, [$0.baseAddress], [2], 1, buffer.floatChannelData![0], buffer.floatChannelData![1], Int32(n))
            }
            buffer.frameLength = AVAudioFrameCount(n)
            try output!.write(from: buffer)
            done += n
            progress(min(1, Double(done) / expected))
        }
        output = nil  // closes the file
        if FileManager.default.fileExists(atPath: target.path) {
            _ = try FileManager.default.replaceItemAt(target, withItemAt: part)
        } else {
            try FileManager.default.moveItem(at: part, to: target)
        }
    }
}
