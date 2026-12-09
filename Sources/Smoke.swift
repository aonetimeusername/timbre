import AppKit
import Foundation

/// `Timbre --smoke`: the real app model and live loop on a loopback device (BlackHole), with the built-in test
/// signal instead of a tap. No permission prompts, nothing audible, no windows, settings not saved.
enum Smoke {
    private static var failures = 0
    private static func check(_ name: String, _ ok: Bool, _ detail: String = "") {
        print("\(ok ? "ok  " : "FAIL") \(name)\(detail.isEmpty ? "" : "  [\(detail)]")")
        if !ok { failures += 1 }
    }
    private static func spin(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }

    /// Energy of the processed output per channel, from the analyzer's debug tap.
    private final class Meter {
        private var lock = os_unfair_lock()
        private var l = 0.0, r = 0.0, n = 0
        func feed(_ p: UnsafePointer<Float>, _ frames: Int) {
            var a = 0.0, b = 0.0
            for i in 0..<frames { a += Double(p[2 * i] * p[2 * i]); b += Double(p[2 * i + 1] * p[2 * i + 1]) }
            os_unfair_lock_lock(&lock); l += a; r += b; n += frames; os_unfair_lock_unlock(&lock)
        }
        func reset() { os_unfair_lock_lock(&lock); l = 0; r = 0; n = 0; os_unfair_lock_unlock(&lock) }
        func db() -> (l: Double, r: Double, frames: Int) {
            os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }
            let f = max(n, 1)
            return (10 * log10(max(l / Double(f), 1e-14)), 10 * log10(max(r / Double(f), 1e-14)), n)
        }
    }

    static func run(_ args: [String]) -> Int32 {
        // Another Timbre's global tap would hear the test signal and play it through the speakers.
        let me = ProcessInfo.processInfo.processIdentifier
        let others = NSWorkspace.shared.runningApplications.filter {
            $0.processIdentifier != me && ($0.bundleIdentifier == Bundle.main.bundleIdentifier || $0.localizedName == "Timbre")
        }
        if let o = others.first, !args.contains("--force") {
            print("smoke: Timbre is running (pid \(o.processIdentifier), \(o.bundleURL?.path ?? "?")): its tap would play the "
                  + "test signal through the speakers. Quit it first (pkill -x Timbre), or pass --force.")
            return 2
        }
        setenv("TIMBRE_FRESH", "1", 1)
        NSApplication.shared.setActivationPolicy(.prohibited)
        guard let bh = CA.devices().compactMap({ OutputDevice($0) }).first(where: { $0.name.contains("BlackHole") }) else {
            print("smoke: needs a BlackHole loopback device (brew install blackhole-2ch)")
            return 2
        }
        let seconds = CLI.number(args, "--seconds") ?? 15
        let m = AppModel()
        AppModel.shared = m
        m.engine.useTap = false
        m.engine.outputOverrideUID = bh.uid
        m.start()
        m.panelVisible = true
        let meter = Meter()
        m.analyzer.debugPost = { p, n in meter.feed(p, n) }
        // start the engine directly (startEngine() would ask for the system audio permission)
        m.compose()
        m.engine.start()
        m.analyzer.start(engine: m.engine)
        m.engine.setTestInput(true)
        print("smoke: \(bh.name), test signal for \(Int(seconds)) s…")
        spin(seconds)

        check("engine runs on the loopback", m.engineState == .active, "\(m.engineState)")
        let c = m.lastControl
        check("auto level and tonal balance update live", m.stats.controls > 0 && abs(c.trimDb) <= 6 && c.boostScale >= 0 && c.boostScale <= 1,
              String(format: "%d updates, trim %+.1f dB, boosts x%.2f, measured %+.1f dB", m.stats.controls, c.trimDb, c.boostScale, c.measuredDiff))
        check("parameters reach the engine", m.stats.pushes > 0, "\(m.stats.composes) composes, \(m.stats.pushes) pushes")
        let spec = m.meters.snapshot.spectrumOut
        check("spectrum for the panel", spec.count == Analyzer.displayBands.count && (spec.max() ?? -100) > -70,
              String(format: "%d bands, max %.0f dB", spec.count, Double(spec.max() ?? -100)))
        let cl = m.analyzer.classifier
        check("SoundAnalysis classifier runs", cl.results > 0 && cl.lastError == nil,
              "\(cl.results) results, kind \(cl.kind.rawValue)\(cl.lastError.map { ", error \($0)" } ?? "")")
        let before = meter.db()
        check("processed test signal flows out", before.frames > 0 && before.l > -60 && before.r > -60,
              String(format: "L %.1f dB, R %.1f dB, %d frames", before.l, before.r, before.frames))

        // Hearing test: first step is the left ear at 1 kHz, the music must be muted
        var runner: HearingTestRunner? = HearingTestRunner(model: m)
        runner!.start()
        spin(1.6)
        meter.reset()
        spin(3)
        let tone = meter.db()
        check("hearing test: tone only in the left ear, music muted", tone.l > -60 && tone.l < -15 && tone.r < -90 && m.testRunning,
              String(format: "L %.1f dB, R %.1f dB", tone.l, tone.r))
        // Abandon it without cancelling (like switching sections mid-test): everything must come back
        runner = nil
        spin(0.6)
        meter.reset()
        spin(2)
        let after = meter.db()
        check("abandoned test gives the sound back", !m.testRunning && after.l > -60 && after.r > -60 && abs(after.l - after.r) < 6,
              String(format: "L %.1f dB, R %.1f dB, test running %@", after.l, after.r, m.testRunning ? "yes" : "no"))

        m.engine.stop()
        print(failures == 0 ? "smoke: all passed" : "smoke: \(failures) failed")
        return failures == 0 ? 0 : 1
    }
}
