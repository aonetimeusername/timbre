import Foundation

/// Command-line entry points. Return nil to start the normal app.
enum CLI {
    static func value(_ args: [String], _ name: String) -> String? {
        guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
        return args[i + 1]
    }
    static func number(_ args: [String], _ name: String) -> Double? { value(args, name).flatMap(Double.init) }

    static func run(_ args: [String]) -> Int32? {
        guard args.count > 1 else { return nil }
        switch args[1] {
        case "--selftest":
            return SelfTest.run()
        case "--render":
            return render(Array(args.dropFirst(2)))
        case "--probe":
            Log.echo = true
            return Probe.run(Array(args.dropFirst(2)))
        case "--hrir":
            // inspect Apple's generic HRTF: --hrir [rate] [taps]
            let rate = Double(args.count > 2 ? args[2] : "48000") ?? 48000, taps = Int(args.count > 3 ? args[3] : "256") ?? 256
            for az in [0.0, -30, -60, -90, -110, -135, 180, 30, 110] {
                do { print(String(format: "%5.0f°  ", az) + HRIR.describe(try HRIR.measure(azimuth: az, rate: rate, taps: taps), rate: rate)) }
                catch { print("\(az): \(error)") }
            }
            return 0
        case "--hrir-table":
            do { try HRIR.writeTable(to: args.count > 2 ? args[2] : "Core/tb_hrir.h"); print("written"); return 0 }
            catch { print("\(error)"); return 1 }
        case "--spatial-demo":
            return SpatialDemo.run(Array(args.dropFirst(2)))
        case "--smoke":
            return Smoke.run(Array(args.dropFirst(2)))
        case "--snapshot":
            return SnapshotRunner.run(Array(args.dropFirst(2)))
        case "--help", "-h":
            print("""
            Timbre command line
              --selftest                         DSP and smart-layer checks, no audio device
              --spatial-demo song.mp3 [--start 45 --seconds 60 --original --check]
                                                 play the song with Timbre's headphone sound through Apple's spatial
                                                 audio (quits the menu-bar Timbre for the test, starts it again after)
              --render in out.wav [options]      process a file exactly like the live app
                  --kind laptop|headphones|speaker|external   --size small|medium|large
                  --mode music|movie|voice|game|night|pure     --adaptive
                  --bass -1..1 --clarity -1..1 --space 0..1 --energy 0..1
                  --volume-db -20 (system volume, for loudness compensation)   --noise 0..1 (noise around)
                  --start 30 --seconds 30   --ab (blind A/B of the same excerpt: out.A.wav, out.B.wav, out.ab.wav
                    and the answer in out.key.txt; same loudness, no clipping; --clip 8 --preroll 15 --ab-seed 1
                    --ab-lufs -15: both at that loudness if -1 dBTP allows, for a round of several files)
                  --speakers 30 (headphones listening test: the result as two virtual speakers at ±30°, Apple's
                    renderer)   --speakers-room 0.3 (its small-room reverb)   --speakers-algo auto|hrtfhq|sphericalhead
                    --speakers-eq 1 (how much of the renderer's own colour to remove, measured on a centred signal)
                  --strength 1.5 (a fixed dose instead of the one Timbre picks: 1.5 headphones music, else 1)
                  --start-trim -5 (the auto level's trim at the start, as the app restores a device's last; 0 cold)
                  --curve (print the EQ curve and DSP params)   --set vb=0,hpf=40,amb=0 (tuning experiments:
                    hpf vb vbhz ex exhz width spatial amb comp spread spreadus spreadg, eq=0 flattens the EQ;
                    sub=3,lowmid=-2,air=2 add tone shapes in dB: shelf 70 Hz, bell 300 Hz, shelf 10 kHz)
              --probe [devices|plumbing]         audio devices / engine plumbing test (BlackHole, no tap)
              --snapshot dir [filter]            offscreen PNGs of the UI (light and dark; TIMBRE_LANG=en|ru)
              --smoke [--seconds 15]             live loop on BlackHole with the test signal (no tap, no prompts;
                                                 refuses while another Timbre runs, --force to override)
              --probe apps                       which processes Core Audio reports as playing / recording
            """)
            return 0
        default:
            return nil
        }
    }

    static func render(_ a: [String]) -> Int32 {
        let files = a.filter { !$0.hasPrefix("--") && Double($0) == nil && !["laptop", "headphones", "speaker", "external", "small", "medium", "large", "music", "movie", "voice", "game", "night", "pure", "auto", "hrtfhq", "sphericalhead"].contains($0) }
        guard files.count >= 2 else { print("usage: --render in out.wav [options]"); return 2 }
        let inURL = URL(fileURLWithPath: files[0]), outURL = URL(fileURLWithPath: files[1])
        let kind = value(a, "--kind").flatMap(DeviceKind.init(rawValue:)) ?? .laptop
        var settings = DeviceSettings.defaults(for: kind)
        if let s = value(a, "--size").flatMap(SpeakerSize.init(rawValue:)) { settings.size = s }
        if let v = number(a, "--bass") { settings.macros.bass = v }
        if let v = number(a, "--clarity") { settings.macros.clarity = v }
        if let v = number(a, "--space") { settings.macros.space = v }
        if let v = number(a, "--energy") { settings.macros.energy = v }
        if let v = number(a, "--strength") { Composer.doseOverride = v }  // bench: a fixed dose instead of Composer.dose
        settings.adaptive = a.contains("--adaptive")
        var r = OfflineRender(settings: settings)
        r.mode = value(a, "--mode").flatMap(SoundMode.init(rawValue:)) ?? .music
        r.volumeDb = number(a, "--volume-db")
        r.startTrimDb = number(a, "--start-trim") ?? 0
        r.noise = number(a, "--noise") ?? 0
        r.adaptive = settings.adaptive
        r.enabled = !a.contains("--bypass")
        r.debug = a.contains("--debug")
        if let set = value(a, "--set") {
            for pair in set.split(separator: ",") {
                let kv = pair.split(separator: "=").map(String.init)
                guard kv.count == 2, OfflineRender.Overrides.keys.contains(kv[0]), let v = Double(kv[1]) else {
                    print("--set: expected key=value with keys \(OfflineRender.Overrides.keys.joined(separator: ", ")), got \(pair)")
                    return 2
                }
                r.overrides[kv[0]] = v
            }
        }
        do {
            // --ab renders up to 15 s of the song before the excerpt (--preroll), so the auto level and the track
            // balance have settled when the comparison starts, as they would have in the app
            let start = max(number(a, "--start") ?? 0, 0), secs = number(a, "--seconds") ?? 0
            let ab = a.contains("--ab")
            let pre = ab || a.contains("--preroll") ? min(start, max(number(a, "--preroll") ?? 15, 0)) : 0
            let (xAll, rate) = try OfflineRender.load(inURL, start: start - pre, seconds: secs > 0 ? secs + pre : 0)
            let (yAll, rep) = r.process(xAll, rate: rate)
            // the excerpt itself, the processed one moved back by the engine latency so both line up sample for sample
            let skip = min(Int((pre * rate).rounded()), xAll.count / 2), lat = rep.latencyFrames
            let frames = max(xAll.count / 2 - skip - lat, 0)       // the last `lat` frames have no processed twin
            let x = Array(xAll[(2 * skip)..<(2 * (skip + frames))])
            var y = [Float](repeating: 0, count: 2 * frames)
            for i in 0..<frames {
                y[2 * i] = yAll[2 * (skip + i + lat)]
                y[2 * i + 1] = yAll[2 * (skip + i + lat) + 1]
            }
            // offline only, for listening tests: the result as two speakers in front of the listener
            var speakersLine: String?
            if let angle = number(a, "--speakers") {
                let room = number(a, "--speakers-room") ?? 0
                let algo = value(a, "--speakers-algo").flatMap(Binaural.Algorithm.init(rawValue:)) ?? .auto
                let feq = number(a, "--speakers-eq") ?? 1
                y = try Binaural.render(y, rate: rate, angle: angle, room: room, algorithm: algo, frontalEQ: feq)
                speakersLine = String(format: "speakers  two virtual speakers at ±%.0f°, room %.2f, %@ renderer (Apple), its colour removed %.0f%%",
                                      angle, room, algo.rawValue, feq * 100)
            }
            try OfflineRender.write(outURL, samples: y, rate: rate)
            let tpIn = Measure.truePeak(x), tpOut = Measure.truePeak(y)
            var abLine: String?
            if ab { abLine = try writeBlindAB(x: x, y: y, rate: rate, base: outURL.deletingPathExtension().path, args: a) }

            print(String(format: "%@ · %@ · %.1f s @ %.0f Hz%@", kind.rawValue, r.mode.rawValue, Double(frames) / rate, rate,
                         pre > 0 ? String(format: " (after %.0f s preroll)", pre) : ""))
            let refIn = Measure.lufs(x, rate: rate), refOut = Measure.lufs(y, rate: rate)
            print(String(format: "loudness  in %.1f LUFS  out %.1f LUFS  (%+.1f LU, app meter%@)   BS.1770: %.1f -> %.1f (%+.1f LU)",
                         rep.inLUFS, rep.outLUFS, rep.outLUFS - rep.inLUFS, pre > 0 ? " incl. preroll" : "", refIn, refOut, refOut - refIn))
            print(String(format: "peak      in %.1f dBTP  out %.1f dBTP   limiter max %.1f dB, >3 dB in %.0f%% of time   auto-level trim %+.1f dB, boosts x%.2f, room made %.1f dB",
                         Measure.db(tpIn), Measure.db(tpOut), rep.minLimiterDb, rep.heavyLimitShare * 100, rep.finalTrim, rep.boostScale, rep.headroomDb))
            print(String(format: "settled   last third: limiter max %.1f dB, >1.5 dB in %.0f%% of time", rep.tailLimiterDb, rep.tailHeavyShare * 100))
            print(String(format: "speed     %.0fx real time   badges: %@", rep.realtimeFactor, rep.badges.joined(separator: ", ")))
            // octave-band change, out minus in: "bands" is the mid (L+R)/2 as before, "side" the stereo difference
            // (L-R)/2, which the mid cannot show (wideners and crossfeed live there)
            let centers: [Double] = [31.5, 63, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
            func octaves(_ v: [Float]) -> [Double] { SpectrumAnalyzer.bands(LTAS.of(v, sampleRate: rate), sampleRate: rate, centers: centers, fraction: 1) }
            let msIn = Measure.midSide(x), msOut = Measure.midSide(y)
            let bi = octaves(msIn.mid), bo = octaves(msOut.mid), si = octaves(msIn.side), so = octaves(msOut.side)
            let labels = ["31", "63", "125", "250", "500", "1k", "2k", "4k", "8k", "16k"]
            if let t = rep.tuning, a.contains("--curve") {
                let hz: [Double] = [40, 60, 80, 100, 125, 160, 200, 250, 315, 400, 630, 1000, 2000, 3150, 5000, 8000, 12500]
                print("curve     " + hz.map { String(format: "%@ %+.1f", $0 >= 1000 ? "\(Int($0 / 1000))k" : "\(Int($0))", t.curveL.value(at: $0)) }.joined(separator: "  "))
                let p = t.params
                print(String(format: "params    hpf %.0f  vbass %.2f @ %.0f Hz  exciter %.2f  width %.2f  spatial %.2f  spread %.2f (%.0f us, g %.2f)  ambience %.2f  comp %.2f  pre %.1f dB  scene %.2f",
                             p.hpfHz, p.vbassAmount, p.vbassHz, p.exciterAmount, p.width, p.spatialAmount, p.spreadAmount, p.spreadDelayUs, p.spreadGain,
                             p.ambience, p.compAmount, p.preGainDb, p.sceneAmount))
            }
            print("bands     " + zip(labels, zip(bo, bi).map { $0 - $1 }).map { String(format: "%@ %+.1f", $0, $1) }.joined(separator: "  "))
            print("side      " + zip(labels, zip(so, si).map { $0 - $1 }).map { String(format: "%@ %+.1f", $0, $1) }.joined(separator: "  "))
            // each ear on its own (what one ear hears changes even when the mid does not)
            func ear(_ v: [Float], _ c: Int) -> [Float] {
                var e = [Float](repeating: 0, count: v.count)
                for i in 0..<(v.count / 2) { e[2 * i] = v[2 * i + c]; e[2 * i + 1] = v[2 * i + c] }
                return e
            }
            for (c, name) in [(0, "left      "), (1, "right     ")] {
                let d = zip(octaves(ear(y, c)), octaves(ear(x, c))).map { $0 - $1 }
                print(name + zip(labels, d).map { String(format: "%@ %+.1f", $0, $1) }.joined(separator: "  "))
            }
            print(String(format: "stereo    side/mid in %.1f dB  out %.1f dB", Measure.sideToMidDb(x), Measure.sideToMidDb(y)))
            if let l = speakersLine { print(l) }
            if let l = abLine { print(l) }
            return 0
        } catch {
            print("render failed: \(error)")
            return 1
        }
    }

    /// Gains that put x and y at the same BS.1770 loudness (the louder one goes down), then both together at most
    /// -1 dBTP.
    /// `target` (LUFS): bring both there instead, as far as -1 dBTP allows (one level for a whole listening round).
    static func matchGains(_ x: [Float], _ y: [Float], rate: Double, target: Double? = nil) -> (x: Float, y: Float, lx: Double, ly: Double, common: Float) {
        let lx = Measure.lufs(x, rate: rate), ly = Measure.lufs(y, rate: rate)
        var gx: Float = 1, gy: Float = 1
        if lx > ly { gx = Float(pow(10, (ly - lx) / 20)) } else { gy = Float(pow(10, (lx - ly) / 20)) }
        let tp = max(Measure.truePeak(x) * gx, Measure.truePeak(y) * gy)
        var want: Float = 1
        if let t = target { want = Float(pow(10, (t - min(lx, ly)) / 20)) }
        let common = min(want, Float(pow(10, -1.0 / 20)) / max(tp, 1e-9))
        return (gx * common, gy * common, lx, ly, common)
    }

    /// Blind A/B: the same excerpt as A and B (which is which at random, see the .key.txt), matched to the same
    /// BS.1770 loudness by lowering the louder one, then both lowered together to -1 dBTP. Nothing is clipped.
    /// Writes base.A.wav, base.B.wav (whole excerpt), base.ab.wav (the first --clip seconds, default 8, as
    /// A, B, A, B with short pauses) and base.key.txt. --ab-seed N repeats the same assignment.
    static func writeBlindAB(x: [Float], y: [Float], rate: Double, base: String, args a: [String]) throws -> String {
        let target = number(a, "--ab-lufs")
        let m = matchGains(x, y, rate: rate, target: target)
        let (lx, ly, gx, gy, common) = (m.lx, m.ly, m.x, m.y, m.common)
        let xs = x.map { $0 * gx }, ys = y.map { $0 * gy }
        var seed = UInt64(number(a, "--ab-seed") ?? Double(UInt32.random(in: 0...UInt32.max)))
        seed = seed &* 6364136223846793005 &+ 1442695040888963407
        let processedIsA = (seed >> 33) & 1 == 1
        let (pa, pb) = processedIsA ? (ys, xs) : (xs, ys)
        try OfflineRender.write(URL(fileURLWithPath: base + ".A.wav"), samples: pa, rate: rate)
        try OfflineRender.write(URL(fileURLWithPath: base + ".B.wav"), samples: pb, rate: rate)

        // the short clip has its own loudness: match it on itself, not on the whole excerpt
        let frames = x.count / 2
        let clip = min(frames, Int((max(number(a, "--clip") ?? 8, 1) * rate).rounded()))
        let cm = matchGains(Array(x[0..<(2 * clip)]), Array(y[0..<(2 * clip)]), rate: rate, target: target)
        let ca = (processedIsA ? y : x)[0..<(2 * clip)].map { $0 * (processedIsA ? cm.y : cm.x) }
        let cb = (processedIsA ? x : y)[0..<(2 * clip)].map { $0 * (processedIsA ? cm.x : cm.y) }
        let gap = Int(0.5 * rate), fade = max(1, Int(0.01 * rate))
        var seq: [Float] = []
        for (k, src) in [ca, cb, ca, cb].enumerated() {
            for i in 0..<clip {
                let w = Float(min(1, Double(min(i, clip - 1 - i)) / Double(fade)))
                seq.append(src[2 * i] * w)
                seq.append(src[2 * i + 1] * w)
            }
            if k < 3 { seq += [Float](repeating: 0, count: 2 * gap) }
        }
        try OfflineRender.write(URL(fileURLWithPath: base + ".ab.wav"), samples: seq, rate: rate)
        let key = """
        A = \(processedIsA ? "Timbre" : "original")
        B = \(processedIsA ? "original" : "Timbre")
        original \(String(format: "%.1f LUFS, played at %+.1f dB", lx, 20 * log10(Double(gx))))
        Timbre   \(String(format: "%.1f LUFS, played at %+.1f dB", ly, 20 * log10(Double(gy))))
        both at the same loudness (BS.1770), true peak at most -1 dBTP, nothing clipped
        (the A B A B clip in .ab.wav is matched on itself the same way)

        """
        try key.write(toFile: base + ".key.txt", atomically: true, encoding: .utf8)
        return String(format: "A/B       blind: %@.A.wav / .B.wav, .ab.wav (A B A B, %.0f s each), answer in .key.txt; matched %.1f LU apart before, both at %+.1f dB common",
                      (base as NSString).lastPathComponent, Double(clip) / rate, ly - lx, 20 * log10(Double(common)))
    }
}
