import CoreAudio
import Foundation

/// `Timbre --probe devices` lists what Core Audio sees; `--probe plumbing [uid]` runs the real engine and IOProc
/// on a test signal into a loopback device (BlackHole by default) without a tap, so nothing is heard and no
/// permission is needed.
enum Probe {
    static func run(_ args: [String]) -> Int32 {
        switch args.first ?? "devices" {
        case "plumbing": return plumbing(uid: args.dropFirst().first)
        case "apps": return apps()
        default: return devices()
        }
    }

    /// What Core Audio says each process is doing, and the hint auto mode would take from it.
    static func apps() -> Int32 {
        for p in CA.processes() {
            let pid = CA.pid(ofProcess: p)
            let out = CA.isRunningOutput(p), inp = CA.isRunningInput(p)
            guard out || inp else { continue }
            let b = CA.bundleID(ofProcess: p), path = CA.executablePath(pid: pid)
            print("\(out ? "OUT" : "   ") \(inp ? "IN " : "   ") pid \(pid)  \(b ?? "-")  \(path.map { ($0 as NSString).lastPathComponent } ?? "")  hint \(AppHint.of(bundleID: b, path: path))")
        }
        return 0
    }

    static func devices() -> Int32 {
        let def = CA.defaultOutput()
        print("System Audio Recording permission: \(AudioCapturePermission.status.rawValue)")
        print("own process object: \(CA.processObject(pid: getpid()).map(String.init) ?? "none")")
        for id in CA.devices() {
            guard let d = OutputDevice(id) else { continue }
            let outs = CA.streamChannels(id, kAudioObjectPropertyScopeOutput)
            let ins = CA.streamChannels(id, kAudioObjectPropertyScopeInput)
            let vol = (CA.volumeDb(id).map { String(format: "%.1f dB", $0) } ?? "-") + (CA.canSetVolumeDb(id) ? " (settable)" : "") + (CA.isMuted(id) ? " muted" : "")
            print(String(format: "%@ %@  [%@]  transport %@  out %@ in %@  %.0f Hz  vol %@  kind %@%@",
                         id == def ? "*" : " ", d.name, d.uid, CA.fourCC(d.transport), outs.description, ins.description,
                         CA.nominalRate(id), vol, d.guessedKind.rawValue, d.unsupportedReason.map { "  (skip: \($0))" } ?? ""))
        }
        print("processes running input / output:")
        for p in CA.processes() {
            let i = CA.isRunningInput(p), o = CA.isRunningOutput(p)
            guard i || o else { continue }
            let pid = CA.pid(ofProcess: p)
            let devs = CA.inputDevices(ofProcess: p).map { CA.name($0) }
            print("  pid \(pid) \(CA.bundleID(ofProcess: p) ?? CA.executablePath(pid: pid) ?? "?") in:\(i) out:\(o) inputDevices:\(devs)")
        }
        let engine = AudioEngine()
        print("call detector says: \(engine.micUser() ?? "no call")")
        return 0
    }

    static func plumbing(uid: String?) -> Int32 {
        let target = uid ?? CA.devices().compactMap { OutputDevice($0) }.first { $0.name.contains("BlackHole") }?.uid
        guard let target else { print("no loopback device found; pass a device UID"); return 2 }
        let engine = AudioEngine()
        engine.outputOverrideUID = target
        engine.useTap = false
        engine.pauseForCalls = false
        var settings = DeviceSettings.defaults(for: .laptop)
        settings.adaptive = false
        let tuning = Composer.compose(TuningContext(settings: settings), sampleRate: 48000)
        engine.setParams(tuning.params)
        engine.start()
        engine.setTestInput(true)
        guard engine.state.isRunning else { print("engine did not start: \(engine.state)"); return 1 }
        var ring = [Float](repeating: 0, count: 2 * 48000)
        var got = 0
        var peak: Float = 0
        let until = Date().addingTimeInterval(3)
        while Date() < until {
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            let n = engine.withEngine { e in tb_read_ring(e, 1, &ring, 48000) } ?? 0
            got += Int(n)
            for i in 0..<(2 * Int(n)) { peak = max(peak, abs(ring[i])) }
        }
        let s = engine.hostStats()
        var m = tb_meters()
        engine.withEngine { tb_get_meters($0, &m) }
        print(String(format: "device %@ @ %.0f Hz, latency ~%.1f ms", engine.device?.name ?? "?", engine.sampleRate, engine.latencyMs))
        if let s {
            print("callbacks \(s.callbacks), frames \(s.frames) (\(String(format: "%.2f", Double(s.frames) / engine.sampleRate)) s), buffer \(s.lastFrames), in-buffers \(s.inputBuffers), out-buffers \(s.outputBuffers)")
            print(String(format: "load avg %.2f%%  max %.2f%%", s.load * 100, s.maxLoad * 100))
        }
        print(String(format: "processed frames read back %d, output peak %.3f, limiter %.1f dB", got, peak, m.limGainDb))
        engine.stop()
        let ok = (s?.callbacks ?? 0) > 50 && got > 48000 && peak > 0.01 && peak <= 1
        print(ok ? "plumbing: ok" : "plumbing: FAILED")
        return ok ? 0 : 1
    }
}
