import BandstandCore
import BandstandDSP
import SwiftUI

@main
struct BandstandApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("Bandstand", id: "main") {
            MainView().environment(delegate.studio)
        }
        .defaultSize(width: 1120, height: 820)
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .undoRedo) {
                Button("Undo EQ change") { delegate.studio.undo() }.keyboardShortcut("z")
                Button("Redo EQ change") { delegate.studio.redo() }.keyboardShortcut("z", modifiers: [.command, .shift])
            }
        }
        MenuBarExtra {
            QuickPanel().environment(delegate.studio)
        } label: {
            Image(systemName: delegate.studio.isRunning ? "music.quarternote.3" : "music.note")
        }
        .menuBarExtraStyle(.window)
        Settings { SettingsView().environment(delegate.studio) }
    }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    private static let snapshotFolder: URL? = {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count else { return nil }
        return URL(filePath: args[i + 1])
    }()
    let studio = Studio(rehearsal: snapshotFolder != nil)

    func applicationDidFinishLaunching(_: Notification) {
        if let folder = Self.snapshotFolder { Snapshots(studio: studio, folder: folder).run() }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_: NSApplication) -> Bool { false }
    func applicationWillTerminate(_: Notification) { studio.shutDown() }
}

/// Developer aid: `Bandstand --snapshot <folder>` feeds the engine noise, draws each screen to a PNG and quits.
/// It opens no audio device and saves nothing.
@MainActor final class Snapshots {
    let studio: Studio, folder: URL
    init(studio: Studio, folder: URL) { self.studio = studio; self.folder = folder }

    func run() {
        Task { @MainActor in
            for w in NSApp.windows { w.orderOut(nil) }
            for (app, volume) in zip(studio.apps, [1, 1.2, 0.5, 0.8, 1]) {
                var mix = AppMix(); mix.volume = volume; mix.bypassEQ = app.name == "Podcasts"
                studio.setMix(mix, for: app)
            }
            studio.profile.softwareVolume = 0.7
            studio.use(Preset.builtIn[1])
            await shoot("graphic", dark: false)
            studio.edit("x") { $0.layout = .thirtyOne; $0.thirtyOneGains = (0..<31).map { 7 * sin(Double($0) / 4.2) } }
            await shoot("graphic31", dark: true)
            studio.edit("back") { $0.layout = .ten }  // shrinking the band count once crashed; keep exercising it
            await shoot("graphic10", dark: true)
            studio.use(Preset.builtIn[4])
            studio.profile.stage.bassAmount = 1
            studio.profile.stage.bassOn = true
            await shoot("bass", dark: false)
            studio.profile.stage.bassOn = false
            studio.edit("y") { $0 = EQSettings(parametric: [
                Band(type: .lowShelf, frequency: 90, gain: 6, q: 0.8), Band(frequency: 420, gain: -4.5, q: 1.4),
                Band(frequency: 3100, gain: 3.5, q: 2.2), Band(type: .highShelf, frequency: 9000, gain: -3, q: 0.7)]) }
            studio.profile.stage.room = .hall
            studio.profile.stage.roomOn = true
            studio.profile.stage.surroundOn = true
            await shoot("parametric", dark: true)
            studio.profile.stage.roomOn = false
            studio.profile.stage.surroundOn = false
            studio.edit("z") { $0.mode = .simple; $0.bass = 5; $0.mid = -2; $0.treble = 4 }
            studio.profile.stage.reverbOn = true  // reverb alone
            await shoot("simple", dark: false)
            studio.profile.stage.reverbOn = false
            studio.profile.stage.surroundOn = true
            studio.profile.stage.slowedOn = true
            if let i = CommandLine.arguments.firstIndex(of: "--song"), i + 1 < CommandLine.arguments.count {
                try? studio.deck.open(URL(filePath: CommandLine.arguments[i + 1]))
                await shoot("song", dark: true)
            }
            await shoot("menu", dark: true, view: AnyView(QuickPanel().environment(studio)), size: nil)
            NSApp.terminate(nil)
        }
    }

    private func play() {
        let n = 24000
        var state = 0.0, x = [Float](repeating: 0, count: n * 2)
        for i in 0..<n {
            state = 0.985 * state + 0.03 * Double.random(in: -1...1)
            let v = Float(state + 0.06 * Double.random(in: -1...1) + 0.1 * sin(Double(i) * 0.0288) + 0.05 * sin(Double(i) * 0.13))
            x[i * 2] = v; x[i * 2 + 1] = v
        }
        var l = [Float](repeating: 0, count: n), r = l
        x.withUnsafeBufferPointer { bs_engine_process(studio.engine.dsp, [$0.baseAddress], [2], 1, &l, &r, Int32(n)) }
    }

    private func shoot(_ name: String, dark: Bool, view: AnyView? = nil, size: CGSize? = CGSize(width: 1080, height: 820)) async {
        let host = NSHostingView(rootView: view ?? AnyView(MainView().environment(studio)))
        host.frame.size = size ?? host.fittingSize
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        window.orderBack(nil)
        for _ in 0..<12 { play(); try? await Task.sleep(for: .milliseconds(60)) }
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(host.bounds.width * 2), pixelsHigh: Int(host.bounds.height * 2),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return }
        rep.size = host.bounds.size  // Retina
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: folder.appending(path: name + ".png"))
        window.orderOut(nil)
    }
}
