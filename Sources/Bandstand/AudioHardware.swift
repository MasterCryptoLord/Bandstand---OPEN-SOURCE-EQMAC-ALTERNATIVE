import AppKit
import AudioToolbox
import CoreAudio

struct AudioError: LocalizedError {
    var step: String
    var status: OSStatus
    var errorDescription: String? {
        let be = UInt32(bitPattern: status).bigEndian
        let code = withUnsafeBytes(of: be) { Array($0) }
        let text = code.allSatisfy { $0 >= 32 && $0 < 127 } ? String(decoding: code, as: UTF8.self) : "\(status)"
        return "\(step) failed (\(text))."
    }
}

func check(_ status: OSStatus, _ step: String) throws {
    if status != noErr { throw AudioError(step: step, status: status) }
}

/// Thin typed access to Core Audio objects.
extension AudioObjectID {
    static let system = AudioObjectID(kAudioObjectSystemObject)

    static func address(_ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                        _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        .init(mSelector: s, mScope: scope, mElement: element)
    }

    func value<T>(_ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                  default fallback: T) -> T {
        var a = Self.address(s, scope), size = UInt32(MemoryLayout<T>.size), v = fallback
        let status = withUnsafeMutablePointer(to: &v) { AudioObjectGetPropertyData(self, &a, 0, nil, &size, $0) }
        return status == noErr ? v : fallback
    }

    func string(_ s: AudioObjectPropertySelector) -> String? {
        var a = Self.address(s), size = UInt32(MemoryLayout<CFString?>.size), v: Unmanaged<CFString>?
        guard AudioObjectGetPropertyData(self, &a, 0, nil, &size, &v) == noErr else { return nil }
        return v?.takeRetainedValue() as String?
    }

    func list<T>(_ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                 of: T.Type) -> [T] {
        var a = Self.address(s, scope), size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(self, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<T>.stride
        return Array(unsafeUninitializedCapacity: count) { buffer, used in
            let ok = AudioObjectGetPropertyData(self, &a, 0, nil, &size, buffer.baseAddress!) == noErr
            used = ok ? Int(size) / MemoryLayout<T>.stride : 0
        }
    }

    func isSettable(_ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope) -> Bool {
        var a = Self.address(s, scope), settable = DarwinBoolean(false)
        return AudioObjectHasProperty(self, &a) && AudioObjectIsPropertySettable(self, &a, &settable) == noErr && settable.boolValue
    }

    @discardableResult
    func set<T>(_ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                to v: T) -> OSStatus {
        var a = Self.address(s, scope), v = v
        return AudioObjectSetPropertyData(self, &a, 0, nil, UInt32(MemoryLayout<T>.size), &v)
    }
}

/// Keeps a property listener alive until released.
final class PropertyWatch {
    private let object: AudioObjectID, queue: DispatchQueue, block: AudioObjectPropertyListenerBlock
    private var address: AudioObjectPropertyAddress

    init(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
         _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, queue: DispatchQueue, _ action: @escaping () -> Void) {
        self.object = object
        self.queue = queue
        address = AudioObjectID.address(selector, scope)
        block = { _, _ in action() }
        AudioObjectAddPropertyListenerBlock(object, &address, queue, block)
    }
    deinit { AudioObjectRemovePropertyListenerBlock(object, &address, queue, block) }
}

struct OutputDevice: Identifiable, Hashable {
    var objectID: AudioObjectID
    var uid: String
    var name: String
    var transport: UInt32
    var id: String { uid }

    init?(_ object: AudioObjectID) {
        guard object != kAudioObjectUnknown, let uid = object.string(kAudioDevicePropertyDeviceUID) else { return nil }
        objectID = object
        self.uid = uid
        name = object.string(kAudioObjectPropertyName) ?? "Unnamed output"
        transport = object.value(kAudioDevicePropertyTransportType, default: 0)
    }

    private init(sample name: String) { (objectID, uid, self.name, transport) = (kAudioObjectUnknown, "sample", name, 0) }
    static let sample = OutputDevice(sample: "Headphones")

    static var current: OutputDevice? {
        OutputDevice(AudioObjectID.system.value(kAudioHardwarePropertyDefaultOutputDevice, default: kAudioObjectUnknown))
    }

    static var all: [OutputDevice] {
        AudioObjectID.system.list(kAudioHardwarePropertyDevices, of: AudioObjectID.self)
            .filter { !$0.list(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput, of: AudioObjectID.self).isEmpty }
            .filter { $0.value(kAudioDevicePropertyIsHidden, default: UInt32(0)) == 0 }
            .compactMap(OutputDevice.init)
            .filter { !$0.uid.hasPrefix(TapEngine.aggregatePrefix) }
    }

    func makeDefault() {
        AudioObjectID.system.set(kAudioHardwarePropertyDefaultOutputDevice, to: objectID)
    }

    var sampleRate: Double { objectID.value(kAudioDevicePropertyNominalSampleRate, default: Float64(48000)) }

    static let volumeSelector = kAudioHardwareServiceDeviceProperty_VirtualMainVolume
    var hasVolume: Bool { objectID.isSettable(Self.volumeSelector, kAudioObjectPropertyScopeOutput) }
    var volume: Double {
        get { Double(objectID.value(Self.volumeSelector, kAudioObjectPropertyScopeOutput, default: Float32(1))) }
        nonmutating set { objectID.set(Self.volumeSelector, kAudioObjectPropertyScopeOutput, to: Float32(newValue)) }
    }

    var symbol: String {
        let n = name.lowercased()
        if n.contains("headphone") || n.contains("airpods") || n.contains("buds") { return "headphones" }
        switch transport {
        case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort: return "display"
        case kAudioDeviceTransportTypeAirPlay: return "airplayaudio"
        case kAudioDeviceTransportTypeBuiltIn: return "laptopcomputer"
        default: return "hifispeaker"
        }
    }
}

/// An app that has audio open, with every helper process that plays on its behalf.
struct AudioApp: Identifiable, Hashable {
    var id: String  // bundle identifier, or path when there is none
    var name: String
    var bundleURL: URL?
    var processes: [AudioObjectID]
    var isPlaying: Bool

    /// Browsers and web-based apps play through helper processes. This finds the app the user would recognise.
    private static let responsiblePID: (@convention(c) (pid_t) -> pid_t)? = {
        guard let s = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") else { return nil }
        return unsafeBitCast(s, to: (@convention(c) (pid_t) -> pid_t).self)
    }()

    private static func executable(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        return proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : nil
    }

    /// Apps every Mac has, for previews.
    static var samples: [AudioApp] {
        ["Music", "Podcasts", "QuickTime Player", "Safari", "TV"].compactMap { name in
            let places = ["/System/Applications/", "/System/Cryptexes/App/System/Applications/", "/Applications/"]
            guard let path = places.map({ $0 + name + ".app" }).first(where: FileManager.default.fileExists(atPath:)) else { return nil }
            return AudioApp(id: name, name: name, bundleURL: URL(filePath: path), processes: [], isPlaying: name != "QuickTime Player")
        }
    }

    /// `customized` apps are listed even before they make a sound, so their settings apply from the first note.
    static func running(customized: Set<String> = []) -> [AudioApp] {
        var found: [String: AudioApp] = [:]
        let me = getpid()
        for object in AudioObjectID.system.list(kAudioHardwarePropertyProcessObjectList, of: AudioObjectID.self) {
            let pid: pid_t = object.value(kAudioProcessPropertyPID, default: -1)
            guard pid > 0, pid != me else { continue }
            let playing = object.value(kAudioProcessPropertyIsRunningOutput, default: UInt32(0)) != 0
            let owner = responsiblePID.map { $0(pid) } ?? pid
            guard owner != me else { continue }
            let app = NSRunningApplication(processIdentifier: owner > 0 ? owner : pid) ?? NSRunningApplication(processIdentifier: pid)
            // Command-line players are not apps, so they go by their file.
            guard let key = app.flatMap({ $0.bundleIdentifier ?? $0.bundleURL?.path }) ?? executable(owner > 0 ? owner : pid) else { continue }
            // Background agents hold audio open without ever being something you would mix.
            guard app?.activationPolicy == .regular || playing || customized.contains(key) else { continue }
            let name = app?.localizedName ?? (key as NSString).lastPathComponent
            if var existing = found[key] {
                existing.processes.append(object)
                existing.isPlaying = existing.isPlaying || playing
                found[key] = existing
            } else {
                found[key] = AudioApp(id: key, name: name, bundleURL: app?.bundleURL, processes: [object], isPlaying: playing)
            }
        }
        return found.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

/// macOS asks for "System Audio Recording" before a tap yields sound. Without it a tap is silent, so the
/// state must be known before anything is muted.
enum CapturePermission {
    enum State { case allowed, denied, notAsked }
    private static let service = "kTCCServiceAudioCapture" as CFString
    private static let tcc = dlopen("/System/Library/PrivateFrameworks/TCC.framework/TCC", RTLD_NOW)

    static var state: State {
        typealias Preflight = @convention(c) (CFString, CFDictionary?) -> Int
        guard let tcc, let s = dlsym(tcc, "TCCAccessPreflight") else { return .allowed }
        switch unsafeBitCast(s, to: Preflight.self)(service, nil) {
        case 0: return .allowed
        case 1: return .denied
        default: return .notAsked
        }
    }

    static func request(_ done: @escaping @MainActor (Bool) -> Void) {
        typealias Request = @convention(c) (CFString, CFDictionary?, @escaping @convention(block) (Bool) -> Void) -> Void
        guard let tcc, let s = dlsym(tcc, "TCCAccessRequest") else { return Task { @MainActor in done(true) }.discard() }
        unsafeBitCast(s, to: Request.self)(service, nil) { ok in Task { @MainActor in done(ok) } }
    }

    static func openSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture")!)
    }
}

extension Task { func discard() {} }
