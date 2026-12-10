import Foundation

/// `Timbre --selftest`: checks the DSP and the smart layer without any audio device. Exit code 0 = all good.
enum SelfTest {
    private static var failures = 0

    private static func check(_ name: String, _ ok: Bool, _ detail: String = "") {
        print("\(ok ? "ok  " : "FAIL") \(name)\(detail.isEmpty ? "" : "  [\(detail)]")")
        if !ok { failures += 1 }
    }

    /// Runs mono/stereo arrays through a fresh engine with the given params; returns output (L, R).
    static func run(_ p: tb_params, l: [Float], r: [Float], fs: Double = 48000, warm: Int = 0) -> ([Float], [Float]) {
        guard let e = tb_engine_create(fs) else { return ([], []) }
        defer { tb_engine_destroy(e) }
        var params = p
        tb_set_params(e, &params)
        var ol = [Float](repeating: 0, count: l.count), or = ol
        var pos = 0
        while pos < l.count {
            let n = min(480, l.count - pos)
            l.withUnsafeBufferPointer { lp in
                r.withUnsafeBufferPointer { rp in
                    ol.withUnsafeMutableBufferPointer { olp in
                        or.withUnsafeMutableBufferPointer { orp in
                            tb_process(e, lp.baseAddress! + pos, rp.baseAddress! + pos, olp.baseAddress! + pos, orp.baseAddress! + pos, Int32(n))
                        }
                    }
                }
            }
            pos += n
        }
        return (ol, or)
    }

    static func sine(_ f: Double, _ amp: Float, _ n: Int, fs: Double = 48000) -> [Float] {
        (0..<n).map { amp * Float(sin(2 * Double.pi * f * Double($0) / fs)) }
    }

    static func rms(_ x: ArraySlice<Float>) -> Double {
        sqrt(x.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(max(x.count, 1)))
    }

    static func flatParams() -> tb_params {
        var p = tb_params()
        tb_params_default(&p)
        p.ceilingDb = 0
        return p
    }

    /// Energy of `x` at frequency f (single-bin DFT), linear amplitude.
    static func tone(_ x: ArraySlice<Float>, _ f: Double, fs: Double = 48000) -> Double {
        var re = 0.0, im = 0.0
        for (k, v) in x.enumerated() {
            let ph = 2 * Double.pi * f * Double(k) / fs
            re += Double(v) * cos(ph)
            im += Double(v) * sin(ph)
        }
        return 2 * sqrt(re * re + im * im) / Double(x.count)
    }

    static func run() -> Int32 {
        HRIR.installScene()
        failures = 0
        let fs = 48000.0
        let n = Int(fs) * 2

        // 1. Transparent when nothing is asked for (1 kHz passes at unity)
        do {
            let x = sine(1000, 0.1, n)
            let (y, _) = run(flatParams(), l: x, r: x)
            let g = 20 * log10(rms(y[(n / 2)...]) / rms(x[(n / 2)...]))
            check("flat chain is transparent at 1 kHz", abs(g) < 0.05, String(format: "%+.3f dB", g))
        }

        // 2. One bell does what it says
        do {
            var p = flatParams()
            Composer.setBands(&p, [(1000, 2.0, 6.0, -6.0)])
            let x = sine(1000, 0.05, n)
            let (yl, yr) = run(p, l: x, r: x)
            let gl = 20 * log10(rms(yl[(n / 2)...]) / rms(x[(n / 2)...]))
            let gr = 20 * log10(rms(yr[(n / 2)...]) / rms(x[(n / 2)...]))
            let model = tb_bell_db(fs, 1000, 2, 6, 1000)
            check("bell +6 dB left / -6 dB right", abs(gl - 6) < 0.1 && abs(gr + 6) < 0.1 && abs(model - 6) < 0.01,
                  String(format: "L %+.2f R %+.2f model %+.2f", gl, gr, model))
        }

        // 3. The least-squares fit follows a demanding curve
        do {
            let target = Curve.lowShelf(100, 6) + Curve.bell(3000, octaves: 1, -4) + Curve.highShelf(10000, 3)
            let g = EQBank.fit(target, sampleRate: fs)
            let resp = EQBank.response(gains: g, sampleRate: fs)
            var worst = 0.0
            for (i, f) in Grid.freqs.enumerated() where f >= 30 && f <= 16000 { worst = max(worst, abs(resp.db[i] - target.db[i])) }
            check("EQ fit within 0.75 dB (30 Hz – 16 kHz)", worst < 0.75, String(format: "worst %.2f dB", worst))
        }

        // 4. Limiter holds the ceiling even with +12 dB into it
        do {
            var p = flatParams()
            p.ceilingDb = -1
            p.outGainDb = 12
            var x = sine(80, 0.9, n)
            for i in 0..<n where i % 4800 < 50 { x[i] = (i % 2 == 0) ? 1 : -1 }   // clicks
            let (y, _) = run(p, l: x, r: x)
            let peak = y.map { abs($0) }.max() ?? 0
            let ceil = Float(pow(10, -1.0 / 20))
            check("limiter never exceeds the ceiling", peak <= ceil + 1e-4, String(format: "peak %.4f ceiling %.4f", peak, ceil))
        }

        // 5. Bypass gives back the input, delayed by exactly the reported latency
        do {
            var p = flatParams()
            p.enabled = 0
            Composer.setBands(&p, [(200, 1, 9, 9)])
            p.exciterAmount = 1
            let x = (0..<n).map { _ in Float.random(in: -0.5...0.5) }
            guard let e = tb_engine_create(fs) else { return 1 }
            let lat = Int(tb_engine_latency(e))
            tb_engine_destroy(e)
            let (y, _) = run(p, l: x, r: x)
            var err: Float = 0
            for i in (n / 2)..<n { err = max(err, abs(y[i] - x[i - lat])) }
            check("bypass is bit-exact after the crossfade", err < 1e-6, "latency \(lat) frames, err \(err)")
        }

        // 6. Psychoacoustic bass: 50 Hz in, harmonics at 100/150 Hz out
        do {
            var p = flatParams()
            p.vbassAmount = 1
            p.vbassHz = 90
            p.hpfHz = 80
            let x = sine(50, 0.3, n)
            let (y, _) = run(p, l: x, r: x)
            let h2 = tone(y[(n / 2)...], 100), h3 = tone(y[(n / 2)...], 150), f1 = tone(y[(n / 2)...], 50)
            let off = run(flatParams(), l: x, r: x).0
            let h2off = tone(off[(n / 2)...], 100)
            check("virtual bass adds 2nd/3rd harmonics", h2 > 0.03 && h3 > 0.004 && h2off < 0.001,
                  String(format: "50 Hz %.3f  100 Hz %.3f  150 Hz %.3f  (off: %.4f)", f1, h2, h3, h2off))
        }

        // 7. Garbage in does not poison the chain
        do {
            var p = flatParams()
            p.compAmount = 0.8
            p.ambience = 1
            var x = sine(440, 0.2, n)
            x[1000] = .nan
            x[2000] = .infinity
            let (y, _) = run(p, l: x, r: x)
            check("NaN / Inf input stays finite", y.allSatisfy { $0.isFinite })
        }

        // 8. Test tone generator: exact level, program muted underneath
        do {
            guard let e = tb_engine_create(fs) else { return 1 }
            var p = flatParams()
            tb_set_params(e, &p)
            var t = tb_tone(active: 1, freqHz: 1000, levelDb: -20, channelMask: 2, pulsed: 0)
            tb_set_tone(e, &t)
            let music = sine(300, 0.5, n)
            var ol = [Float](repeating: 0, count: n), or = ol
            tb_process(e, music, music, &ol, &or, Int32(n))
            tb_engine_destroy(e)
            let right = 20 * log10(tone(or[(n / 2)...], 1000) + 1e-12)
            let leftAll = rms(ol[(n / 2)...])
            let leak = tone(or[(n / 2)...], 300)
            check("tone: -20 dBFS on the right only, music muted", abs(right + 20) < 0.1 && leftAll < 1e-4 && leak < 1e-4,
                  String(format: "R %.2f dBFS, L rms %.1e, music %.1e", right, leftAll, leak))
        }

        // 9. A normal ear gets (almost) no hearing compensation
        do {
            let freqs: [Double] = [250, 500, 1000, 2000, 3000, 4000, 6000, 8000]
            let normal = freqs.map { -75 + HearingProfile.reference($0) }
            let profile = HearingProfile(date: Date(), freqs: freqs, left: normal, right: normal, deviceName: "test")
            let c = profile.compensation()
            let worst = c.left.db.map { abs($0) }.max() ?? 0
            var weak = normal
            weak[6] += 20; weak[7] += 24      // high-frequency loss
            let comp2 = HearingProfile(date: Date(), freqs: freqs, left: weak, right: normal, deviceName: "test").compensation()
            let lift = comp2.left.value(at: 7000)
            check("hearing: normal ear ~flat, 20 dB loss at 6–8 kHz lifted on that ear only",
                  worst < 0.3 && lift > 7 && lift <= 9.01 && abs(comp2.right.value(at: 7000)) < 0.3,
                  String(format: "normal worst %.2f dB, lift %.1f dB", worst, lift))
        }

        // 10. Loudness meter calibration (1 kHz sine at -20 dBFS in both channels = -20 LUFS)
        do {
            let x = sine(997, 0.1, n * 2)
            var inter = [Float](repeating: 0, count: x.count * 2)
            for i in 0..<x.count { inter[2 * i] = x[i]; inter[2 * i + 1] = x[i] }
            let m = LoudnessMeter(sampleRate: fs)
            m.keepBlocks = true
            inter.withUnsafeBufferPointer { m.feed($0.baseAddress!, frames: x.count) }
            check("loudness meter reads -20 LUFS", abs(m.integrated + 20) < 0.3, String(format: "%.2f LUFS", m.integrated))
        }

        // 11. Full chain, every effect on, runs far faster than real time
        do {
            let settings = DeviceSettings.defaults(for: .headphones)
            var ctx = TuningContext(settings: settings)
            ctx.adaptive = Curve.bell(100, octaves: 1, 2)
            var tuning = Composer.compose(ctx, sampleRate: fs)
            tuning.params.vbassAmount = 1
            tuning.params.exciterAmount = 1
            tuning.params.ambience = 1
            tuning.params.compAmount = 1
            let seconds = 20
            let x = (0..<(Int(fs) * seconds)).map { _ in Float.random(in: -0.3...0.3) }
            // CPU time of this thread: a Mac that sleeps mid-run doesn't count as slow processing
            let t0 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            let (y, _) = run(tuning.params, l: x, r: x)
            let speed = Double(seconds) / max(Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - t0) / 1e9, 1e-6)
            check("full chain speed (x real time, one core)", speed > 40 && y.allSatisfy { $0.isFinite }, String(format: "%.0fx", speed))
        }

        // 12. Composer, built-in speakers at low volume with the bass knob up. Small ones (Air, 13"): no boost they
        //     cannot play, harmonics instead. Large ones (14/16" Pro): their own bass is kept (no high-pass, nothing
        //     added below the woofers). Both: the upper-bass boosts never stack past the cap (the large ones' own
        //     sound has a higher one), and without that sound the large ones are as before it: few harmonics, 4 dB.
        do {
            let saved = Composer.laptopSpeakers, savedVoicing = Composer.voicing
            defer { Composer.laptopSpeakers = saved; Composer.voicing = savedVoicing }
            Composer.voicing = Composer.Voicing()
            var s = DeviceSettings.defaults(for: .laptop)
            s.macros.bass = 1
            var ctx = TuningContext(settings: s)
            ctx.volumeDb = -40
            ctx.adaptive = Curve.lowShelf(150, 6)                  // the track balance asks for a lot more bass
            func maxBoost(_ t: Tuning, _ lo: Double, _ hi: Double) -> Double {
                Grid.freqs.enumerated().filter { $0.element >= lo && $0.element < hi }.map { t.curveL.db[$0.offset] }.max() ?? 0
            }
            Composer.laptopSpeakers = .small
            let small = Composer.compose(ctx, sampleRate: fs)
            Composer.laptopSpeakers = .large
            let large = Composer.compose(ctx, sampleRate: fs)
            Composer.voicing = .off
            let plain = Composer.compose(ctx, sampleRate: fs)
            Composer.voicing = Composer.Voicing()
            let cap = Composer.smallSpeakerBassCapDb + 0.05, capLarge = Composer.voicing.bassCap + 0.05
            let ok = maxBoost(small, 20, 90) <= 0.01 && small.params.vbassAmount > 0.5 && small.params.hpfHz > 0
                && large.params.hpfHz == 0 && maxBoost(large, 20, 67) <= 0.01
                && maxBoost(small, 20, 300) <= cap && maxBoost(large, 20, 300) <= capLarge
                && plain.params.hpfHz == 0 && plain.params.vbassAmount < 0.5 && maxBoost(plain, 20, 300) <= cap
            check("built-in speakers: small get harmonics, large keep their own bass, no stacked bass boost", ok,
                  String(format: "small: below 90 Hz %+.1f dB, vbass %.2f, hpf %.0f | large: vbass %.2f, hpf %.0f | max to 300 Hz %+.1f / %+.1f dB",
                         maxBoost(small, 20, 90), small.params.vbassAmount, small.params.hpfHz, large.params.vbassAmount,
                         large.params.hpfHz, maxBoost(small, 20, 300), maxBoost(large, 20, 300)))
        }

        // 12a. Auto level, a trim that must not run away. While the engine keeps the programme silent and the input
        //      plays on, the output meter only decays: following it raised the trim to +12 dB. A raise left over
        //      after a break is dropped. A limiter working this deep pulls a wrong trim down in a few ticks.
        do {
            let rate = 48000.0, n = 4800
            var noise = [Float](repeating: 0, count: 2 * n)
            let zeros = [Float](repeating: 0, count: 2 * n)
            var seed: UInt32 = 7
            for i in 0..<(2 * n) { seed = seed &* 1664525 &+ 1013904223; noise[i] = (Float(seed >> 8) / 8388608 - 1) * 0.1 }
            func run(_ lv: AutoLevel, ticks: Int, out: [Float], programme: Double, limiter: Double = 0) {
                for _ in 0..<ticks {
                    noise.withUnsafeBufferPointer { lv.pre.feed($0.baseAddress!, frames: n) }
                    out.withUnsafeBufferPointer { lv.post.feed($0.baseAddress!, frames: n) }
                    _ = lv.update(target: 0, limiterDb: limiter, wet: 1, programme: programme)
                }
            }
            let gated = AutoLevel(sampleRate: rate, speakerLowHz: 0), blind = AutoLevel(sampleRate: rate, speakerLowHz: 0)
            let sound = noise
            for lv in [gated, blind] { run(lv, ticks: 60, out: sound, programme: 1) }        // settled on the same sound
            let settled = gated.trimDb
            run(gated, ticks: 60, out: zeros, programme: 0)                                   // silenced, and told so
            run(blind, ticks: 60, out: zeros, programme: 1)                                   // silenced, not told
            run(gated, ticks: 30, out: sound, programme: 1)                                   // back: the output meter catches up
            let back = gated.trimDb
            let stale = AutoLevel(sampleRate: rate, speakerLowHz: 0)
            stale.reset(trim: 12)
            let dropped = stale.resumed()
            let deep = AutoLevel(sampleRate: rate, speakerLowHz: 0)
            deep.reset(trim: 12)
            for _ in 0..<5 { run(deep, ticks: 1, out: sound, programme: 1, limiter: -(deep.trimDb + 2)) }   // the limiter eats the excess
            let ok = abs(settled) < 0.5 && abs(back - settled) < 0.05 && blind.trimDb > settled + 5
                && dropped == 12 && stale.trimDb == 0 && stale.resumed() == 0 && deep.trimDb < 5.5
            check("auto level: no raise while the programme is silent, a stale raise dropped, a deep limiter pulls it down", ok,
                  String(format: "silenced 6 s and 3 s after: trim %+.2f (settled %+.2f; not told: %+.1f) | after a break +12 -> %+.0f | limiter 14 dB deep: +12 -> %+.1f in 0.5 s",
                         back, settled, blind.trimDb, stale.trimDb, deep.trimDb))
        }

        // 12c. What a new output is taken for. A Bluetooth headset's microphone is a device of its own, so a headset
        //      that was renamed (no hint left in the name) is told from a speaker by that sibling.
        do {
            let bt = kAudioDeviceTransportTypeBluetooth, usb = kAudioDeviceTransportTypeUSB
            let uids = ["AA-BB-CC-DD-EE-FF:input", "AA-BB-CC-DD-EE-FF:output", "11-22-33-44-55-66:output", "BuiltInSpeakerDevice"]
            let headsetMic = OutputDevice.hasMicSibling(uid: "AA-BB-CC-DD-EE-FF:output", among: uids)
            let speakerMic = OutputDevice.hasMicSibling(uid: "11-22-33-44-55-66:output", among: uids)
            func guess(_ name: String, _ transport: UInt32, mic: Bool) -> DeviceKind {
                OutputDevice.guessKind(name: name, isBuiltIn: false, dataSource: nil, transport: transport, hasInput: mic)
            }
            let ok = headsetMic && !speakerMic && !OutputDevice.hasMicSibling(uid: "BuiltInSpeakerDevice", among: uids)
                && guess("my ears", bt, mic: headsetMic) == .headphones && guess("kitchen", bt, mic: speakerMic) == .speaker
                && guess("JBL Clip 5", bt, mic: true) == .speaker && guess("QuietComfort Ultra", bt, mic: false) == .headphones
                && guess("DAC", usb, mic: false) == .external
                && OutputDevice.guessKind(name: "MacBook Pro Speakers", isBuiltIn: true, dataSource: "ispk", transport: kAudioDeviceTransportTypeBuiltIn, hasInput: false) == .laptop
                && OutputDevice.guessKind(name: "External Headphones", isBuiltIn: true, dataSource: "hdpn", transport: kAudioDeviceTransportTypeBuiltIn, hasInput: false) == .headphones
            check("new output: a renamed Bluetooth headset is headphones by its microphone, a speaker stays a speaker", ok,
                  "renamed headset with a mic sibling -> \(guess("my ears", bt, mic: headsetMic).rawValue), without one -> \(guess("kitchen", bt, mic: speakerMic).rawValue)")
        }

        // 12d. Closed over-ear headphones: no weight added at 120 Hz, the dose stays at 1 at low volumes, a bass-heavy
        //      master may be thinned (never on earbuds), and settings saved before the choice existed mean earbuds.
        do {
            func tuning(_ fit: HeadphoneFit, bassCut: Double = 0) -> Tuning {
                var s = DeviceSettings.defaults(for: .headphones)
                s.fit = fit
                s.adaptive = bassCut != 0
                var ctx = TuningContext(settings: s)
                ctx.mode = .music
                ctx.volumeDb = -14
                ctx.adaptive = Curve.lowShelf(120, bassCut)
                return Composer.compose(ctx, sampleRate: 48000)
            }
            func at(_ t: Tuning, _ f: Double) -> Double { t.curveL.value(at: f) }
            let was = Composer.overEar
            Composer.overEar = Composer.OverEar()
            let ear = tuning(.inEar), over = tuning(.overEar)
            let earCut = tuning(.inEar, bassCut: -3), overCut = tuning(.overEar, bassCut: -3)
            Composer.overEar = Composer.OverEar(overrides: ["width": 0, "scene": 0, "air": 0, "nonsense": 9])
            let bare = tuning(.overEar)
            Composer.overEar = was
            let old = try? JSONDecoder().decode(DeviceSettings.self, from: Data(#"{"kind":"headphones"}"#.utf8))
            let named = OutputDevice.guessFit(name: "QuietComfort Ultra Headphones") == .overEar
                && OutputDevice.guessFit(name: "QuietComfort Ultra Earbuds") == .inEar
                && OutputDevice.guessFit(name: "AirPods Max") == .overEar && OutputDevice.guessFit(name: "AirPods Pro") == .inEar
                && OutputDevice.guessFit(name: "Studio Buds") == .inEar && OutputDevice.guessFit(name: "my ears") == .inEar
            func width(_ t: Tuning) -> Double { Double(t.params.width) }
            // the auto level of over-ear headphones holds the centre: a widened copy of two unlike channels is not
            // turned down for the loudness its sides gained
            let rate = 48000.0, n = 4800
            var x = [Float](repeating: 0, count: 2 * n), y = [Float](repeating: 0, count: 2 * n)
            var seed: UInt32 = 11
            for i in 0..<(2 * n) { seed = seed &* 1664525 &+ 1013904223; x[i] = (Float(seed >> 8) / 8388608 - 1) * 0.1 }
            for i in 0..<n {
                let m = (x[2 * i] + x[2 * i + 1]) / 2, sd = (x[2 * i] - x[2 * i + 1]) / 2 * 1.6
                y[2 * i] = m + sd; y[2 * i + 1] = m - sd
            }
            func settle(byCentre: Bool) -> Double {
                let lv = AutoLevel(sampleRate: rate, speakerLowHz: 0)
                lv.byCentre = byCentre
                for _ in 0..<80 {
                    x.withUnsafeBufferPointer { lv.pre.feed($0.baseAddress!, frames: n) }
                    y.withUnsafeBufferPointer { lv.post.feed($0.baseAddress!, frames: n) }
                    _ = lv.update(target: 0, limiterDb: 0, wet: 1)
                }
                return lv.trimDb
            }
            let whole = settle(byCentre: false), centre = settle(byCentre: true)
            var overSet = DeviceSettings.defaults(for: .headphones)
            overSet.fit = .overEar
            let ok = at(ear, 120) - at(over, 120) > 3 && at(over, 120) < 1 && at(over, 12000) - at(bare, 12000) > 1
                && ear.dose > 1.4 && over.dose == 1 && width(over) > 1.5 && width(over) < width(ear) && over.params.sceneAmount > 0.9
                && at(overCut, 60) < at(over, 60) - 2 && at(earCut, 60) >= at(ear, 60) - 0.05
                && width(bare) == 1 && bare.params.sceneAmount == 0
                && old?.fit == .inEar && named
                && whole < -1.5 && abs(centre) < 0.3
                && Composer.levelByCentre(overSet) && !Composer.levelByCentre(DeviceSettings.defaults(for: .headphones))
            check("over-ear headphones: no bass added, dose 1, a bass-heavy master thinned, old settings mean earbuds", ok,
                  String(format: "120 Hz: earbuds %+.1f, over-ear %+.1f dB | dose %.2f / %.2f | width %.2f / %.2f | 60 Hz under a -3 dB track cut: %+.1f / %+.1f dB | widened copy, output not fed back: the whole loudness drives the trim to %+.1f, the centre holds it at %+.1f",
                         at(ear, 120), at(over, 120), ear.dose, over.dose, width(ear), width(over), at(earCut, 60) - at(ear, 60), at(overCut, 60) - at(over, 60),
                         whole, centre))
        }

        // 12e. The Bluetooth link's estimate for the signal-path picture: a running signal through AAC and back in
        //      blocks of uneven size stays lined up with what went in (a wrong delay would make the difference as
        //      loud as the signal), keeps its level, and differs far below the music.
        do {
            let rate = 48000.0, n = 96000
            var x = [Float](repeating: 0, count: 2 * n)
            var seed: UInt32 = 5
            var low: Float = 0
            for i in 0..<n {
                let t = Double(i) / rate
                seed = seed &* 1664525 &+ 1013904223
                low += ((Float(seed >> 8) / 8388608 - 1) - low) * 0.05                  // noise that falls with frequency
                let tone = Float(0.2 * sin(2 * .pi * 110 * t) + 0.12 * sin(2 * .pi * 440 * t) + 0.06 * sin(2 * .pi * 2500 * t))
                x[2 * i] = tone + 0.3 * low
                x[2 * i + 1] = tone * 0.8 - 0.2 * low
            }
            var signal = 0.0, error = 0.0, frames = 0
            var delay = -1
            if let codec = LinkCodec(rate: rate) {
                delay = codec.delay
                var pos = 0, k = 0
                while pos < n {
                    let take = min([1600, 1601, 733, 4096, 37][k % 5], n - pos)
                    let r = x.withUnsafeBufferPointer { codec.follow($0.baseAddress! + 2 * pos, frames: take) }
                    if pos > 9600 { signal += r.signal; error += r.error }            // past the codec's start
                    frames += r.decoded.count / 2
                    pos += take; k += 1
                }
            }
            let below = 10 * log10(max(signal, 1e-12) / max(error, 1e-12))
            let trip = LinkCodec.roundTrip(x, rate: rate, kbps: 256, kind: .lc)
            let kept = trip?.report.kept[5] ?? -99            // 1 kHz third octave
            check("link estimate: AAC round trip stays lined up in a stream, keeps the level, differs far below the music",
                  delay > 500 && delay < 4000 && below > 25 && frames > n - 8192 && abs(kept) < 0.5 && trip?.report.delay == delay,
                  String(format: "delay %d frames, %d of %d frames back, difference %.1f dB below the signal, 1 kHz kept %+.2f dB", delay, frames, n, below, kept))
        }

        // 12g. A rate the link's codec cannot run at never ends the app: a Bluetooth headset drops to 8-24 kHz
        //      the moment an app uses its microphone, and the encoder answers a bad setting with an exception.
        //      Every rate either gives no codec or one that takes a block.
        do {
            var said: [String] = []
            var ok = true
            for rate in [8000.0, 16000, 22050, 24000, 32000, 44100, 48000, 88200, 96000, 192000] {
                for kind in [LinkCodec.Kind.lc, .eld] {
                    for kbps in [256, 192, 64] {
                        guard let codec = LinkCodec(rate: rate, kbps: kbps, kind: kind) else {
                            if rate == 44100 || rate == 48000, kbps >= 192 { ok = false; said.append("none at \(Int(rate)) \(kind.rawValue) \(kbps)") }
                            continue
                        }
                        if rate < LinkCodec.lowestRate { ok = false; said.append("a codec at \(Int(rate))") }
                        let x = [Float](repeating: 0.1, count: 2 * 3000)
                        _ = x.withUnsafeBufferPointer { codec.follow($0.baseAddress!, frames: 3000) }
                    }
                }
            }
            check("link estimate: call-mode and odd sample rates give no codec instead of ending the app", ok,
                  said.isEmpty ? "8 to 192 kHz, both codecs, three bitrates" : said.joined(separator: ", "))
        }

        // 12f. The link report sees what a lossy codec does to a loud master: music flattened at full scale comes
        //      back with peaks above it (a decoder that clamped its output would hide them from the report), and
        //      the same music 3 dB lower comes back under full scale.
        do {
            let rate = 48000.0, n = 96000
            var loud = [Float](repeating: 0, count: 2 * n)
            for i in 0..<n {
                let t = Double(i) / rate
                let v = 1.1 * sin(2 * .pi * 55 * t) + 0.7 * sin(2 * .pi * 1370 * t) + 0.5 * sin(2 * .pi * 5210 * t) + 0.4 * sin(2 * .pi * 9130 * t)
                loud[2 * i] = Float(min(max(v, -1), 1))
                loud[2 * i + 1] = Float(min(max(0.9 * v, -1), 1))
            }
            let quiet = loud.map { $0 * 0.707 }
            let a = LinkCodec.roundTrip(loud, rate: rate, kbps: 256, kind: .lc)?.report
            let b = LinkCodec.roundTrip(quiet, rate: rate, kbps: 256, kind: .lc)?.report
            check("link report: a master flattened at full scale comes back above it, the same 3 dB lower does not",
                  (a?.peakIn ?? -9) > -0.01 && (a?.oversIn ?? 1) == 0 && (a?.peakOut ?? 0) > 0.2 && (a?.overs ?? 0) > 100
                      && (a?.overWindows ?? 0) > 0.05 && (b?.overs ?? 1) == 0 && (b?.peakOut ?? 0) < -1,
                  String(format: "in %+.2f dBFS, out %+.2f dBFS with %d samples above full scale in %.0f %% of 10 ms windows; 3 dB lower: out %+.2f dBFS, %d above",
                         a?.peakIn ?? 0, a?.peakOut ?? 0, a?.overs ?? 0, (a?.overWindows ?? 0) * 100, b?.peakOut ?? 0, b?.overs ?? -1))
        }

        // 12b. The large built-in speakers' own sound at a normal volume: body where the woofers play and nothing
        //      below them, air on top; a track the balance already brightened stays under the treble cap; in a call
        //      and with the sound switched off the tone is the preset alone.
        do {
            let saved = Composer.laptopSpeakers, savedVoicing = Composer.voicing
            defer { Composer.laptopSpeakers = saved; Composer.voicing = savedVoicing }
            Composer.laptopSpeakers = .large
            Composer.voicing = Composer.Voicing()
            var ctx = TuningContext(settings: DeviceSettings.defaults(for: .laptop))
            ctx.mode = .music
            ctx.volumeDb = -11
            func at(_ t: Tuning, _ hz: Double) -> Double {
                t.curveL.db[Grid.freqs.enumerated().min { abs($0.element - hz) < abs($1.element - hz) }!.offset]
            }
            let on = Composer.compose(ctx, sampleRate: fs)
            ctx.adaptive = Curve.highShelf(3000, 6)                 // the track balance asks for a lot more treble
            let bright = Composer.compose(ctx, sampleRate: fs)
            ctx.adaptive = .flat
            Composer.voicing = .off
            let off = Composer.compose(ctx, sampleRate: fs)
            ctx.mode = .voice                                       // a call: with the sound and without it, the same
            let callOff = Composer.compose(ctx, sampleRate: fs)
            Composer.voicing = Composer.Voicing()
            let callOn = Composer.compose(ctx, sampleRate: fs)
            let call = callOn.curveL.db == callOff.curveL.db && callOn.params.vbassAmount == callOff.params.vbassAmount
                && Composer.headroomCap(volumeDb: -24, kind: .laptop, mode: .voice) == 4
                && Composer.headroomBase(volumeDb: -24, kind: .laptop, mode: .voice) == 0
            let v = Composer.Voicing()
            let top = Grid.freqs.enumerated().filter { $0.element > 2500 }.map { bright.curveL.db[$0.offset] }.max() ?? 0
            let ok = at(on, 110) > at(off, 110) + 0.8 * v.body && at(on, 50) <= 0.01 && at(on, 12500) > at(off, 12500) + 0.6 * v.air
                && at(on, 320) < at(off, 320) && on.params.vbassAmount > off.params.vbassAmount + 0.8 * Float(v.vb)
                && on.params.hpfHz == 0 && top <= v.trebleCap + 0.05 && abs(at(off, 110)) < 1.5 && call
                && Composer.headroomCap(volumeDb: -24, kind: .laptop, mode: .music) == v.room
                && Composer.headroomBase(volumeDb: -24, kind: .laptop, mode: .music) == v.base
                && Composer.headroomBase(volumeDb: -7, kind: .laptop, mode: .music) == 1       // never past the cap
            check("large built-in speakers: body and air added, nothing below the woofers, treble capped, calls as before", ok,
                  String(format: "110 Hz %+.1f (without %+.1f), 50 Hz %+.1f, 320 Hz %+.1f, 12.5 kHz %+.1f (without %+.1f), vbass %.2f (without %.2f), bright track max %+.1f dB, call the same: %@",
                         at(on, 110), at(off, 110), at(on, 50), at(on, 320), at(on, 12500), at(off, 12500),
                         on.params.vbassAmount, off.params.vbassAmount, top, call ? "yes" : "NO"))
        }

        // 13. Hearing test: a simulated listener with known thresholds (and some indecision) is found within 3 dB
        do {
            var worst = 0.0
            var rng = SystemRandomNumberGenerator()
            for truth in [-95.0, -70.0, -52.0, -30.0] {
                var tr = BekesyTracker()
                var hold = false, wait = 0.0
                while !tr.finished {
                    // hears above the threshold; reacts with a 0.3 s delay, ±1.5 dB fuzz
                    let hears = tr.level > truth + Double.random(in: -1.5...1.5, using: &rng)
                    if hears != hold { wait += 0.02; if wait >= 0.3 { hold = hears; wait = 0 } } else { wait = 0 }
                    tr.step(pressed: hold, dt: 0.02)
                }
                worst = max(worst, abs((tr.threshold ?? 0) - truth))
            }
            var deaf = BekesyTracker()
            while !deaf.finished { deaf.step(pressed: false, dt: 0.02) }
            check("hearing test finds simulated thresholds", worst < 3 && deaf.threshold == deaf.ceilingDb,
                  String(format: "worst error %.1f dB, unheard tone -> %.0f dBFS", worst, deaf.threshold ?? 0))
        }

        // 14. Room measurement: a synthetic room with two bass modes and a 45 Hz speaker roll-off, delayed like
        //     Bluetooth, in noise: the modes come back as cuts, the roll-off as the low limit, the rest stays flat
        do {
            let rate = 48000.0
            func capture(noiseOnly: Bool) -> [Float] { RoomMath.syntheticCapture(rate: rate, noiseOnly: noiseOnly) }
            do {
                let m = try RoomMath.measure(captures: [capture(noiseOnly: false), capture(noiseOnly: false), capture(noiseOnly: false)],
                                             noise: capture(noiseOnly: true), rate: rate)
                let c = RoomMath.correction(m)
                func near(_ f: Double) -> Bell? { c.bells.first { abs(log2($0.hz / f)) < 0.2 } }
                let b63 = near(80), b125 = near(160)
                let flatMid = [500.0, 1000, 2000, 4000, 8000].map { abs(m.response.value(at: $0)) }.max() ?? 99
                let ok = (b63?.db ?? 0) < -3 && (b125?.db ?? 0) < -2 && c.lowLimitHz >= 28 && c.lowLimitHz <= 50
                    && flatMid < 1 && c.tilt.allSatisfy { abs($0) < 0.7 }
                check("room: synthetic modes found, flat elsewhere", ok,
                      String(format: "80 Hz %.1f dB, 160 Hz %.1f dB, low limit %.0f Hz, mids within %.2f dB, quality %.2f",
                             b63?.db ?? 0, b125?.db ?? 0, c.lowLimitHz, flatMid, c.quality))
            } catch {
                check("room: synthetic modes found, flat elsewhere", false, error.localizedDescription)
            }
        }

        // 15. Noise estimate: the microphone hears the speakers (changing music) plus a steady room noise
        do {
            var est = NoiseEstimator()
            let noisePower = pow(10, -48.0 / 10)
            for i in 0..<60 {
                let out = pow(10, (-30 + 8 * sin(Double(i) * 0.7)) / 10)
                est.add(output: out, mic: 0.02 * out + noisePower * Double.random(in: 0.9...1.1))
            }
            let got = est.noiseDb ?? 0
            var quiet = NoiseEstimator()
            for _ in 0..<30 { quiet.add(output: 0, mic: pow(10, -68.0 / 10)) }
            check("noise estimate separates room noise from our own music", abs(got + 48) < 2
                  && NoiseEstimator.factor(noiseDb: quiet.noiseDb) == 0,
                  String(format: "%.1f dBFS (truth -48), quiet room factor %.2f", got, NoiseEstimator.factor(noiseDb: quiet.noiseDb)))
        }

        // 16. Call detector: Apple system services that keep the microphone open are not calls
        do {
            let notCalls = ["com.apple.CoreSpeech", "com.apple.siri.embeddedspeech", "com.apple.SpeechRecognitionCore.speechrecognitiond",
                            "com.apple.assistantd", "com.apple.accessibility.heard"]
            let calls = ["us.zoom.xos", "com.apple.FaceTime", "com.apple.avconferenced", "com.apple.WebKit.GPU",
                         "com.google.Chrome.helper", "ru.keepcoder.Telegram", ""]
            let wrong = notCalls.filter { AudioEngine.countsAsCall(bundleID: $0) } + calls.filter { !AudioEngine.countsAsCall(bundleID: $0) }
            check("call detector skips Siri and dictation, keeps real call apps", wrong.isEmpty,
                  wrong.isEmpty ? "\(notCalls.count) services skipped, \(calls.count) callers kept" : "wrong: \(wrong)")
        }

        // 17. Virtual bass on two notes at once (A1 + D2): harmonics and sum tones, not a comb of difference
        //     products and envelope sidebands (heard as a dirty, buzzing bass)
        do {
            var p = flatParams()
            p.vbassAmount = 1
            p.vbassHz = 100
            let n3 = 3 * 48000
            let f1 = 55.0, f2 = 73.42
            let x = zip(sine(f1, 0.25, n3), sine(f2, 0.25, n3)).map { $0 + $1 }
            var q = flatParams()
            q.vbassAmount = 0
            q.vbassHz = 100
            let (y, _) = run(p, l: x, r: x), (dry, _) = run(q, l: x, r: x)
            let h = zip(y, dry).map { $0 - $1 }                   // the generator's output alone
            var wanted: [Double] = []
            for m in 0...4 { for k in 0...4 where (2...4).contains(m + k) { wanted.append(Double(m) * f1 + Double(k) * f2) } }
            let seg = h[(n3 - 48000)...]
            var good = 0.0, dirt = 0.0
            for f in 80...600 {
                var re = 0.0, im = 0.0
                for (i, v) in seg.enumerated() {
                    let w = 0.5 - 0.5 * cos(2 * Double.pi * Double(i) / 48000)
                    let ph = 2 * Double.pi * Double(f) * Double(i) / 48000
                    re += w * Double(v) * cos(ph); im += w * Double(v) * sin(ph)
                }
                if wanted.contains(where: { abs($0 - Double(f)) <= 2.5 }) { good += re * re + im * im } else { dirt += re * re + im * im }
            }
            let clean = 10 * log10(good / max(dirt, 1e-30))
            check("virtual bass on two notes stays clean", clean > 16, String(format: "harmonics %.1f dB above the rest (old generator: 13)", clean))
        }

        // 18. A loud master just under the ceiling passes untouched: nothing shapes peaks that need no limiting
        do {
            var p = flatParams()
            p.ceilingDb = -0.2
            let x = sine(1000, 0.96, n)
            let (y, _) = run(p, l: x, r: x)
            let s = y[(n / 2)...]
            let thd = tone(s, 3000) / max(tone(s, 1000), 1e-9)
            check("loud master under the ceiling is not distorted", 20 * log10(max(thd, 1e-12)) < -80,
                  String(format: "3rd harmonic %.0f dB", 20 * log10(max(thd, 1e-12))))
        }

        // 19. A clipped, loud master (no headroom at all) on laptop speakers. With room on the volume control the whole
        //     enhancement stays and the level steps down instead; near full volume the enhancement fades toward the
        //     original. Either way the limiter rests once settled.
        do {
            let rate = 48000.0, secs = 40
            var seed: UInt64 = 0x9E3779B97F4A7C15
            func rnd() -> Double { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Double(seed >> 11) / Double(1 << 53) - 0.5 }
            let notes = [41.2, 49.0, 55.0, 61.7]
            let mids = [220.0, 330.0, 440.0, 660.0, 990.0, 1480.0, 2220.0]
            var x = [Float](repeating: 0, count: Int(rate) * secs * 2)
            for i in 0..<(x.count / 2) {
                let t = Double(i) / rate, tk = t.truncatingRemainder(dividingBy: 0.5)
                var v = 0.9 * exp(-tk * 15) * sin(2 * Double.pi * (50 + 80 * exp(-tk * 25)) * tk)
                v += 0.5 * sin(2 * Double.pi * notes[Int(t / 2) % notes.count] * t)
                for (k, f) in mids.enumerated() { v += 0.12 * (0.6 + 0.4 * sin(0.7 * t + Double(k))) * sin(2 * Double.pi * f * t) }
                v += 0.15 * rnd()
                let side = 0.08 * rnd()
                x[2 * i] = Float(max(-1, min(1, 1.8 * v + side)))
                x[2 * i + 1] = Float(max(-1, min(1, 1.8 * v - side)))
            }
            let saved = Composer.laptopSpeakers
            Composer.laptopSpeakers = .large
            var r = OfflineRender(settings: DeviceSettings.defaults(for: .laptop))
            r.volumeDb = -24
            let roomCap = Composer.headroomCap(volumeDb: -24, kind: .laptop, mode: r.mode)     // what the volume gives back
            let (y, rep) = r.process(x, rate: rate)
            r.volumeDb = -2
            let (yFull, repFull) = r.process(x, rate: rate)
            Composer.laptopSpeakers = saved
            func tailLUFS(_ a: [Float]) -> Double {
                let m = LoudnessMeter(sampleRate: rate, speakerLowHz: 75)
                m.keepBlocks = true                               // integrated loudness needs the blocks
                let from = a.count * 2 / 3 / 2 * 2
                a.withUnsafeBufferPointer { m.feed($0.baseAddress! + from, frames: (a.count - from) / 2) }
                return m.integrated
            }
            let diff = tailLUFS(y) - tailLUFS(x), diffFull = tailLUFS(yFull) - tailLUFS(x)
            let ok = rep.boostScale > 0.9 && rep.headroomDb > 0.5 && diff > -(roomCap + 0.5) && rep.tailHeavyShare < 0.05
                && repFull.boostScale < 0.95 && diffFull > -1 && repFull.tailHeavyShare < 0.05
            check("clipped loud master: room made at low volume, faded near full, limiter resting", ok,
                  String(format: "volume -24 dB: boosts x%.2f, %+.1f LU, room %.1f dB, limiter >1.5 dB %.0f%% | volume -2 dB: boosts x%.2f, %+.1f LU, limiter >1.5 dB %.0f%%",
                         rep.boostScale, diff, rep.headroomDb, rep.tailHeavyShare * 100,
                         repFull.boostScale, diffFull, repFull.tailHeavyShare * 100))
            // the same master on a Bluetooth speaker of unknown size: its own limiter budget holds too
            var rs = OfflineRender(settings: DeviceSettings.defaults(for: .speaker))
            rs.volumeDb = -24
            let (ys, repS) = rs.process(x, rate: rate)
            let diffS = tailLUFS(ys) - tailLUFS(x)
            check("clipped loud master on a Bluetooth speaker: limiter resting", repS.tailHeavyShare < 0.05 && diffS > -4.5,
                  String(format: "limiter >1.5 dB %.0f%%, %+.1f LU, room %.1f dB", repS.tailHeavyShare * 100, diffS, repS.headroomDb))
            // and on headphones at full volume: the enhancement stays (2 dB of room at any volume), the image is wider;
            // the dose above 1 is what such a master gives up first (boosts x dose stays at least the full preset)
            var rh = OfflineRender(settings: DeviceSettings.defaults(for: .headphones))
            rh.volumeDb = 0
            let (yh, repH) = rh.process(x, rate: rate)
            let diffH = tailLUFS(yh) - tailLUFS(x)
            let from = yh.count * 2 / 3 / 2 * 2
            let wIn = Measure.sideToMidDb(Array(x[from...])), wOut = Measure.sideToMidDb(Array(yh[from...]))
            check("clipped loud master on headphones at full volume: enhancement kept, wider, limiter resting",
                  repH.boostScale * Composer.dose(kind: .headphones, mode: .music, manual: false, volumeDb: 0) > 0.9
                    && repH.tailHeavyShare < 0.05 && diffH > -3 && wOut > wIn + 1.5,
                  String(format: "boosts x%.2f of the dose, %+.1f LU, room %.1f dB, limiter >1.5 dB %.0f%%, side/mid %.1f -> %.1f dB",
                         repH.boostScale, diffH, repH.headroomDb, repH.tailHeavyShare * 100, wIn, wOut))
        }

        // 19b. Headphone preset: space widens (no crossfeed, at least the knob's 1.6, more with the dose), the tone
        //      shape and the width survive a faded enhancement, pure stays pure, game keeps its crossfeed.
        do {
            var ctx = TuningContext(settings: DeviceSettings.defaults(for: .headphones))
            let t = Composer.compose(ctx, sampleRate: 48000)
            ctx.boostScale = 0
            let faded = Composer.compose(ctx, sampleRate: 48000)
            ctx.mode = .pure
            let pure = Composer.compose(ctx, sampleRate: 48000)
            ctx.mode = .game; ctx.boostScale = 1
            let game = Composer.compose(ctx, sampleRate: 48000)
            func at(_ c: Curve, _ hz: Double) -> Double { c.db[Grid.freqs.firstIndex { $0 >= hz }!] }
            let ok = t.params.width >= 1.6 && t.params.spatialAmount == 0 && t.params.ambience == 0
                && abs(t.params.sceneAmount - 1) < 0.01 && abs(faded.params.sceneAmount - 1) < 0.01
                && pure.params.sceneAmount == 0 && game.params.sceneAmount == 0
                && abs(faded.params.width - t.params.width) < 0.01 && at(faded.curveL, 300) < -0.3 && at(faded.curveL, 16000) > 1.5
                && at(t.curveL, 120) > 2 && at(faded.curveL, 120) < 0.5
                && pure.params.width == 1 && pure.curveL.db.allSatisfy { abs($0) < 1e-9 }
                && game.params.spatialAmount >= 0.6
                && Composer.headroomCap(volumeDb: 0, kind: .headphones) == 2 && Composer.headroomCap(volumeDb: nil, kind: .headphones) == 2
                && Composer.headroomCap(volumeDb: 0, kind: .speaker) == 0 && Composer.headroomCap(volumeDb: -14, kind: .headphones) == 4
            check("headphones: space widens without crossfeed, bass weight fades, air and width kept, pure untouched", ok,
                  String(format: "width %.2f (faded %.2f), crossfeed %.2f, 120 Hz %+.1f dB (faded %+.1f), 300 Hz %+.1f dB, 16 kHz %+.1f dB when faded, game crossfeed %.2f",
                         t.params.width, faded.params.width, t.params.spatialAmount, at(t.curveL, 120), at(faded.curveL, 120),
                         at(faded.curveL, 300), at(faded.curveL, 16000), game.params.spatialAmount))
        }

        // 20. Speaker widener: mono passes bit-exact, the side signal is lifted in its band, a hard-panned source stays
        //     bounded, and the feedback is stable on loud noise at full strength
        do {
            var seed: UInt64 = 42
            func noise(_ count: Int, _ amp: Float) -> [Float] {
                (0..<count).map { _ in
                    seed = seed &* 6364136223846793005 &+ 1442695040888963407
                    return amp * (Float(seed >> 40) / Float(1 << 24) - 0.5) * 2
                }
            }
            var on = flatParams()
            on.spreadAmount = 1
            let x = noise(n, 0.3)
            let (ml, mr) = run(on, l: x, r: x), (fl, _) = run(flatParams(), l: x, r: x)
            let monoExact = zip(ml, fl).allSatisfy { $0 == $1 } && zip(ml, mr).allSatisfy { $0 == $1 }

            // side lift at 600 Hz: a sine in antiphase
            let sn = sine(600, 0.2, n), neg = sn.map { -$0 }
            let (sl, _) = run(on, l: sn, r: neg)
            let lift = 20 * log10(tone(sl[(n / 2)...], 600) / 0.2)

            // hard left
            let (hl, hr) = run(on, l: x, r: [Float](repeating: 0, count: n))
            let hardGain = 20 * log10(max(rms(hl[(n / 2)...]), rms(hr[(n / 2)...])) / rms(x[(n / 2)...]))

            var loud = on
            loud.spreadGain = 0.8
            let big = noise(n * 3, 0.9), other = noise(n * 3, 0.9)
            let (bl, br) = run(loud, l: big, r: other)
            let stable = bl.allSatisfy { $0.isFinite && abs($0) <= 1 } && br.allSatisfy { $0.isFinite && abs($0) <= 1 }
                && rms(bl[(bl.count - n)...]) < 4 * rms(big[(big.count - n)...])
            check("speaker widener: mono untouched, side lifted, bounded, stable", monoExact && lift > 3 && hardGain < 4 && stable,
                  String(format: "mono %@, side +%.1f dB at 600 Hz, hard-panned %+.1f dB, stable %@",
                         monoExact ? "bit-exact" : "CHANGED", lift, hardGain, stable ? "yes" : "NO"))
        }

        // 21. Automatic sound ignores stored knobs; the width choice applies; manual tuning uses its own knobs.
        do {
            let stored = #"{"kind":"laptop","macros":{"bass":0.31,"clarity":0.2,"space":0.45,"energy":0.307},"adaptive":true}"#
            let old = try? JSONDecoder().decode(DeviceSettings.self, from: Data(stored.utf8))
            let preset = DeviceSettings.preset(for: .laptop)
            var s = old ?? DeviceSettings(kind: .laptop)
            let auto = s.effectiveMacros()
            s.spaceChoice = 0.3
            let chosen = s.effectiveMacros()
            s.manual = true
            let manual = s.effectiveMacros()
            let artist = s.effectiveMacros(artist: Macros(bass: -0.5, clarity: 0, space: 0, energy: 0))
            // first switch seeds from what plays, later switches keep the listener's knobs
            var t = DeviceSettings(kind: .laptop)
            t.spaceChoice = 0.6
            t.setManual(true)
            let seeded = t.macros
            t.macros.bass = -0.4
            t.setManual(false); t.setManual(true)
            let kept = t.effectiveMacros()
            var round = s; round.manual = false
            let again = (try? JSONEncoder().encode(round)).flatMap { try? JSONDecoder().decode(DeviceSettings.self, from: $0) }
            let ok = old != nil && old?.manual == false && old?.spaceChoice == nil && auto == preset
                && chosen.space == 0.3 && chosen.bass == preset.bass
                && manual.space == 0.45 && manual.bass == 0.31 && artist.bass == -0.5
                && again?.spaceChoice == 0.3 && again?.effectiveMacros().space == 0.3
                && seeded.space == 0.6 && seeded.bass == preset.bass && kept.bass == -0.4
            check("automatic sound: preset, width choice, manual knobs kept through switches, old settings load", ok,
                  String(format: "old state auto space %.2f, chosen %.2f, manual %.2f", auto.space, chosen.space, manual.space))
        }

        // 22. Dose: Timbre picks it. Headphones playing music get 1.5 of its own sound, but the track balance is not
        //     multiplied and lifts the bass or the treble no further than Timbre's own peak there; hand tuning, other
        //     modes and other outputs stay at 1 (a laptop exactly as without the dose). The bench dose 0 is the sound as
        //     it came.
        do {
            func peak(_ c: Curve, _ r: ClosedRange<Double>) -> Double { zip(Grid.freqs, c.db).filter { r.contains($0.0) }.map { $0.1 }.max() ?? 0 }
            func make(_ kind: DeviceKind, _ adaptive: Curve, dose: Double? = nil, manual: Bool = false, mode: SoundMode = .music) -> Tuning {
                var s = DeviceSettings.defaults(for: kind); s.manual = manual
                var ctx = TuningContext(settings: s); ctx.mode = mode; ctx.adaptive = adaptive; ctx.volumeDb = -14
                Composer.doseOverride = dose
                defer { Composer.doseOverride = nil }
                return Composer.compose(ctx, sampleRate: fs)
            }
            let dull = Curve.highShelf(6000, 4) + Curve.lowShelf(150, 3)      // a dull, thin old record: the balance lifts both
            let plain1 = make(.headphones, .flat, dose: 1), plain = make(.headphones, .flat)
            let hp = make(.headphones, dull), hp1 = make(.headphones, dull, dose: 1)
            let more = plain.dose == 1.5 && plain.curveL.value(at: 125) > plain1.curveL.value(at: 125) * 1.4
                && plain.params.width > plain1.params.width && abs(plain.params.sceneAmount - 1) < 0.001
            let bassOK = peak(hp.curveL, 20...250) <= peak(plain.curveL, 20...250) + 0.01
            let trebleOK = peak(hp.curveL, 3000...20000) <= peak(plain.curveL, 3000...20000) + 0.01
            // below Timbre's own peak the balance still acts, as much as at 1 and no more
            let lift = hp.curveL.value(at: 5000) - plain.curveL.value(at: 5000), lift1 = hp1.curveL.value(at: 5000) - plain1.curveL.value(at: 5000)
            let balanceKept = lift > 0.5 && lift <= lift1 + 0.05
            let lap = make(.laptop, dull), lap1 = make(.laptop, dull, dose: 1)
            let others = lap.dose == 1 && lap.curveL == lap1.curveL && lap.params.width == lap1.params.width
                && make(.headphones, dull, manual: true).dose == 1 && make(.headphones, dull, mode: .movie).dose == 1
                && make(.headphones, dull, mode: .voice).dose == 1
            // the part above 1 comes with the room the volume leaves (none near full volume or when unknown)
            let byVolume = Composer.dose(kind: .headphones, mode: .music, manual: false, volumeDb: -6) == 1
                && Composer.dose(kind: .headphones, mode: .music, manual: false, volumeDb: nil) == 1
                && abs(Composer.dose(kind: .headphones, mode: .music, manual: false, volumeDb: -9) - 1.25) < 0.001
                && Composer.dose(kind: .headphones, mode: .music, manual: false, volumeDb: -24) == 1.5
            let off = make(.laptop, dull, dose: 0)
            let offFlat = off.curveL.db.allSatisfy { abs($0) < 0.01 } && off.params.vbassAmount == 0
                && off.params.spreadAmount == 0 && off.params.width == 1 && off.params.ambience == 0
            check("dose: 1.5 on headphones music, the track balance not multiplied and capped at Timbre's own peaks, 1 elsewhere",
                  more && bassOK && trebleOK && balanceKept && others && offFlat && byVolume,
                  String(format: "125 Hz %+.1f -> %+.1f dB, peaks bass %+.1f (own %+.1f), treble %+.1f (own %+.1f), balance at 5 kHz %+.1f (at 1: %+.1f), laptop same %@, dose 0 flat %@, by volume %@",
                         plain1.curveL.value(at: 125), plain.curveL.value(at: 125), peak(hp.curveL, 20...250), peak(plain.curveL, 20...250),
                         peak(hp.curveL, 3000...20000), peak(plain.curveL, 3000...20000), lift, lift1,
                         others ? "yes" : "NO", offFlat ? "yes" : "NO", byVolume ? "yes" : "NO"))
        }

        // 23. Volume make-up on a fake device: follows the reserve at most 0.5 dB per update, takes volume keys as
        //     they are, gives the volume back on release, on another device, after an unplug and after a crash;
        //     leaves muted, fixed and turned-down devices alone; a coarse device doesn't drift over many cycles; a
        //     device that jumps past the step is put back and left alone.
        do {
            var vol: [AudioDeviceID: Double] = [7: -20, 8: -15, 9: -10, 10: -63.5, 11: -20.3, 12: -21, 13: -20, 14: -20.01]
            var plugged: Set<AudioDeviceID> = [7, 8, 9, 10, 11, 12, 13, 14]
            var lagged: [AudioDeviceID: Double] = [:]          // g: the read right after a write still shows the old value
            var writes = 0
            let ids: [String: AudioDeviceID] = ["a": 7, "b": 8, "c": 9, "d": 10, "e": 11, "f": 12, "g": 13, "h": 14]
            let fake = VolumeMakeup.Backend(
                get: { d in
                    guard plugged.contains(d) else { return nil }
                    if let old = lagged.removeValue(forKey: d) { return old }
                    return vol[d] },
                set: { d, db in
                    guard plugged.contains(d) else { return false }
                    writes += 1
                    if d == 13 || d == 14 { lagged[d] = vol[d] }
                    let v = min(max(db, -63.5), 0)
                    vol[d] = d == 11 ? (v / 1.5).rounded(.down) * 1.5          // e: 1.5 dB steps
                        : d == 12 ? (v / 3).rounded(.up) * 3                    // f: 3 dB steps, rounds up (Bluetooth-like)
                        : (v * 16).rounded() / 16
                    return true },
                canSet: { $0 != 9 }, find: { u in ids[u].flatMap { plugged.contains($0) ? $0 : nil } }, floor: { _ in -63.5 },
                isTimbre: { kill($0, 0) == 0 })
            let suite = "studio.nazaroff.timbre.selftest"
            let defaults = UserDefaults(suiteName: suite)!
            defaults.removePersistentDomain(forName: suite)
            func up(_ m: VolumeMakeup, _ d: AudioDeviceID, _ u: String, _ t: Double, muted: Bool = false, times: Int = 1) {
                for _ in 0..<times { m.update(device: d, uid: u, raw: fake.get(d), target: t, muted: muted) }
            }
            let m = VolumeMakeup(defaults: defaults, backend: fake, log: { _ in })
            up(m, 7, "a", 2.3)
            let firstStep = vol[7]! + 20                                // 0.5: one step per update
            up(m, 7, "a", 2.3, times: 6)
            let raised = vol[7]! + 20                                   // 2.5
            let w1 = writes
            up(m, 7, "a", 2.4)                                          // same target: no write
            let quiet = writes == w1
            vol[7]! -= 6                                                // a volume key press: not fought
            up(m, 7, "a", 2.4)
            let keyKept = abs(vol[7]! - (-23.5)) < 0.07 && writes == w1
            up(m, 7, "a", 4, muted: true)                               // muted: nothing moves
            let mutedKept = writes == w1
            m.release("test")
            let back = abs(vol[7]! - (-26)) < 0.07 && m.applied == 0
            up(m, 7, "a", 3, times: 6)
            up(m, 8, "b", 1, times: 3)                                  // other device: the first one goes back
            let switched = abs(vol[7]! - (-26)) < 0.07 && abs(vol[8]! - (-14)) < 0.07
            // unplugged while raised: remembered, given back when it returns
            plugged.remove(8)
            m.release("device gone")
            plugged.insert(8)
            up(m, 8, "b", 0)
            let unplug = abs(vol[8]! - (-15)) < 0.07
            // crash: a new instance gives back what a dead run left (pid 999999 is not alive)
            let m2 = VolumeMakeup(defaults: defaults, backend: fake, log: { _ in })
            up(m2, 8, "b", 2, times: 4)
            defaults.set(defaults.data(forKey: "volumeMakeupPending2").flatMap { d -> Data? in
                guard var j = try? JSONSerialization.jsonObject(with: d) as? [String: [String: Any]] else { return nil }
                j["b"]?["pid"] = 999999
                return try? JSONSerialization.data(withJSONObject: j) }, forKey: "volumeMakeupPending2")
            let m3 = VolumeMakeup(defaults: defaults, backend: fake, log: { _ in })
            m3.recoverAfterCrash()
            let crash = abs(vol[8]! - (-15)) < 0.07 && defaults.data(forKey: "volumeMakeupPending2") == nil
            // fixed volume and a device turned all the way down: never touched
            let m4 = VolumeMakeup(defaults: defaults, backend: fake, log: { _ in })
            up(m4, 9, "c", 3, times: 6)
            up(m4, 10, "d", 3, times: 6)
            let alone = vol[9] == -10 && vol[10] == -63.5 && m4.applied == 0
            // a coarse device (1.5 dB steps) through 20 raise/release cycles: the listener's level holds
            let m5 = VolumeMakeup(defaults: defaults, backend: fake, log: { _ in })
            vol[11] = -21
            for _ in 0..<20 { up(m5, 11, "e", 2, times: 6); m5.release("cycle") }
            let noDrift = abs(vol[11]! - (-21)) < 0.01
            // a device that rounds a 0.5 dB step up to 3 dB: put back at once and never raised again
            let m6 = VolumeMakeup(defaults: defaults, backend: fake, log: { _ in })
            up(m6, 12, "f", 2, times: 6)
            let w6 = writes
            up(m6, 12, "f", 3, times: 6)
            let noJump = vol[12] == -21 && m6.applied == 0 && writes == w6
            // a device that shows a write one read late (Bluetooth): raised anyway, and given back exactly, also
            // when switched off right after a write that has not shown yet
            let m7 = VolumeMakeup(defaults: defaults, backend: fake, log: { _ in })
            up(m7, 13, "g", 2, times: 12)
            let lagRaised = vol[13]! + 20
            m7.release("off")
            let lagBack1 = abs(vol[13]! - (-20)) < 0.07
            up(m7, 13, "g", 2)                                          // one write still on its way...
            m7.release("off")                                           // ...and off at once
            // the same with a listener level off the device's grid: the rounding left by the give-back is not a raise
            let m8 = VolumeMakeup(defaults: defaults, backend: fake, log: { _ in })
            up(m8, 14, "h", 2, times: 12)
            m8.release("off")
            let w8 = writes
            up(m8, 14, "h", 0, times: 10)
            let lagBack = lagBack1 && abs(vol[13]! - (-20)) < 0.07 && lagRaised > 1.4 && writes <= w8 + 1 && m8.applied == 0
                && abs(vol[14]! - (-20.01)) < 0.07
            defaults.removePersistentDomain(forName: suite)
            check("volume make-up: steps, keys, mute, release, other device, unplug, crash, floor, no drift",
                  abs(firstStep - 0.5) < 0.07 && abs(raised - 2.5) < 0.07 && quiet && keyKept && mutedKept && back && switched
                    && unplug && crash && alone && noDrift && noJump && lagBack,
                  String(format: "first %.2f, raised %.2f dB, key %@, mute %@, back %@, switch %@, unplug %@, crash %@, floor/fixed %@, coarse %.2f dB, jump %@, late device raised %.1f and back %@",
                         firstStep, raised, keyKept ? "kept" : "FOUGHT", mutedKept ? "ok" : "MOVED", back ? "ok" : "NO",
                         switched ? "ok" : "NO", unplug ? "ok" : "NO", crash ? "ok" : "NO", alone ? "ok" : "MOVED", vol[11]!,
                         noJump ? "put back" : "KEPT", lagRaised, lagBack ? "ok" : "NO"))
        }

        // 23b. Volume make-up, the hard cases: switching on again after the listener moved the volume while Timbre was
        //      off never writes the old level back; a give-back that fails (Bluetooth gone between read and write)
        //      keeps the record and gives it back later; a crash right after a first raise that has not shown yet is
        //      still recovered; recovery that can't read the device keeps the record; speakers and headphones that
        //      share one device keep separate raises.
        do {
            var vol: [AudioDeviceID: Double] = [21: -25, 22: -20, 23: -20, 24: -18]
            var failSet: Set<AudioDeviceID> = [], noRead: Set<AudioDeviceID> = [], lag: Set<AudioDeviceID> = [23]
            var lagged: [AudioDeviceID: Double] = [:]
            var route = "spk"                                     // device 24's data source
            let fake = VolumeMakeup.Backend(
                get: { d in
                    if noRead.contains(d) { return nil }
                    if let old = lagged.removeValue(forKey: d) { return old }
                    return vol[d] },
                set: { d, db in
                    if failSet.contains(d) { return false }
                    if lag.contains(d) { lagged[d] = vol[d] }
                    vol[d] = (min(max(db, -63.5), 0) * 16).rounded() / 16
                    return true },
                canSet: { _ in true },
                find: { k in
                    switch k {
                    case "p": return 21
                    case "q": return 22
                    case "r": return 23
                    case "s#spk", "s#hdpn": return k == "s#" + route ? 24 : nil
                    default: return nil
                    } },
                floor: { _ in -63.5 }, isTimbre: { kill($0, 0) == 0 })
            let suite = "studio.nazaroff.timbre.selftest2"
            let defaults = UserDefaults(suiteName: suite)!
            defaults.removePersistentDomain(forName: suite)
            func up(_ m: VolumeMakeup, _ d: AudioDeviceID, _ u: String, _ t: Double, times: Int = 1) {
                for _ in 0..<times { m.update(device: d, uid: u, raw: fake.get(d), target: t, muted: false) }
            }
            func killPid(_ key: String) {
                defaults.set(defaults.data(forKey: "volumeMakeupPending2").flatMap { d -> Data? in
                    guard var j = try? JSONSerialization.jsonObject(with: d) as? [String: [String: Any]] else { return nil }
                    j[key]?["pid"] = 999999
                    return try? JSONSerialization.data(withJSONObject: j) }, forKey: "volumeMakeupPending2")
            }
            // off at -25, the listener goes down to -45 while off, Timbre on again (a rebuild releases first)
            let m = VolumeMakeup(defaults: defaults, backend: fake, log: { _ in })
            up(m, 21, "p", 3, times: 8)
            m.release("off")
            vol[21] = -45
            m.release("rebuild")
            up(m, 21, "p", 0, times: 3)
            let offMove = vol[21] == -45
            // the device drops out between the read and the give-back: remembered, given back when seen again
            let m2 = VolumeMakeup(defaults: defaults, backend: fake, log: { _ in })
            up(m2, 22, "q", 2, times: 6)
            failSet.insert(22)
            m2.release("quit")
            let kept = defaults.data(forKey: "volumeMakeupPending2") != nil && abs(vol[22]! - (-18)) < 0.07
            failSet.remove(22)
            up(m2, 22, "q", 0)
            let failBack = kept && abs(vol[22]! - (-20)) < 0.07
            // a first raise that has not shown yet, then a crash: the next run gives it back
            let m3 = VolumeMakeup(defaults: defaults, backend: fake, log: { _ in })
            up(m3, 23, "r", 2)                                    // written, the read still shows -20
            _ = fake.get(23)                                      // ...and now it has landed: -19.5
            killPid("r")
            let raisedBeforeCrash = abs(vol[23]! - (-19.5)) < 0.07
            noRead.insert(23)
            let m4 = VolumeMakeup(defaults: defaults, backend: fake, log: { _ in })
            m4.recoverAfterCrash()                                // can't read it: the record must survive
            noRead.remove(23)
            let m5 = VolumeMakeup(defaults: defaults, backend: fake, log: { _ in })
            m5.recoverAfterCrash()
            let crashFirst = raisedBeforeCrash && abs(vol[23]! - (-20)) < 0.07
            // speakers raised, headphones plugged into the same device: the headphones are not lowered, and the
            // speakers get their level back when they are the route again
            let m6 = VolumeMakeup(defaults: defaults, backend: fake, log: { _ in })
            up(m6, 24, "s#spk", 2, times: 6)
            route = "hdpn"
            vol[24] = -30                                         // the headphones' own volume
            up(m6, 24, "s#hdpn", 0, times: 3)
            let hpKept = vol[24] == -30
            route = "spk"
            vol[24] = -16                                         // the speakers' volume, still raised by 2 dB
            up(m6, 24, "s#spk", 0)
            let spkBack = abs(vol[24]! - (-18)) < 0.07
            let clean = defaults.data(forKey: "volumeMakeupPending2") == nil
            defaults.removePersistentDomain(forName: suite)
            check("volume make-up: no old level after the listener moved it while off, failed give-back kept, crash after a late first raise, shared device routes",
                  offMove && failBack && crashFirst && hpKept && spkBack && clean,
                  String(format: "off-move %@ (%.1f), failed write %@, late first raise %@, headphones %@, speakers back %@, records %@",
                         offMove ? "kept" : "OVERWRITTEN", vol[21]!, failBack ? "ok" : "LOST", crashFirst ? "ok" : "LOST",
                         hpKept ? "untouched" : "MOVED", spkBack ? "ok" : "NO", clean ? "clean" : "LEFT"))
        }

        // 24. "Hold: original" raised to the processed loudness: the original meets the same look-ahead limiter at the
        //     same ceiling (a gain, not a clipper), and once the level match ends it is bit-exact again.
        do {
            guard let e = tb_engine_create(fs) else { return 1 }
            defer { tb_engine_destroy(e) }
            let lat = Int(tb_engine_latency(e))
            let len = Int(fs) * 4, swap = Int(fs * 1.5)
            let x = sine(1000, 0.98, len)                    // a master at full scale
            var p = flatParams()
            p.enabled = 0
            p.ceilingDb = -0.2
            p.dryGainDb = 2
            tb_set_params(e, &p)
            var y = [Float](repeating: 0, count: len), yr = y
            var pos = 0
            while pos < len {
                if pos == swap { p.dryGainDb = 0; tb_set_params(e, &p) }
                let k = min(480, len - pos)
                x.withUnsafeBufferPointer { xp in
                    y.withUnsafeMutableBufferPointer { yp in
                        yr.withUnsafeMutableBufferPointer { rp in
                            tb_process(e, xp.baseAddress! + pos, xp.baseAddress! + pos, yp.baseAddress! + pos, rp.baseAddress! + pos, Int32(k))
                        }
                    }
                }
                pos += k
            }
            let held = y[(swap / 2)..<swap]
            let peak = held.map { abs($0) }.max() ?? 0
            let thd = 20 * log10(max(tone(held, 3000) / max(tone(held, 1000), 1e-9), 1e-12))
            var err: Float = 0
            for i in (len * 3 / 4)..<len { err = max(err, abs(y[i] - x[i - lat])) }
            check("hold original: limited like the program, never clipped, exact again after",
                  peak <= Float(pow(10, -0.2 / 20)) + 1e-4 && thd < -60 && err < 1e-6,
                  String(format: "peak %.4f, 3rd harmonic %.0f dB, after: err %g", peak, thd, err))
        }

        // 27. Now playing kept across a restart: only while that song can still be playing and its player runs.
        do {
            let t0 = Date(timeIntervalSince1970: 1_000_000)
            let s = NowPlaying.Saved(title: "t", artist: "a", album: "", app: "Spotify", playing: true, remaining: 120, at: t0)
            var paused = s; paused.playing = false
            var unknown = s; unknown.remaining = 0
            let ok = NowPlaying.restorable(s, now: t0 + 60, playerRunning: true)
                && !NowPlaying.restorable(s, now: t0 + 130, playerRunning: true)
                && !NowPlaying.restorable(s, now: t0 + 60, playerRunning: false)
                && !NowPlaying.restorable(paused, now: t0 + 1, playerRunning: true)
                && NowPlaying.restorable(unknown, now: t0 + 200, playerRunning: true)
                && !NowPlaying.restorable(unknown, now: t0 + 400, playerRunning: true)
                && !NowPlaying.restorable(s, now: t0 - 10, playerRunning: true)
            check("now playing kept across a restart only while the song can still play", ok, "")
        }

        // 26. Scene (headphones): only the side signal feeds it, so a centred source passes bit for bit in each ear; a
        //     hard-left source keeps its timbre in the left ear (the reflections are quiet) and stays on the left;
        //     off is bit-exact; a rate without a head-response table leaves it off.
        do {
            let fs = 48000.0, n = Int(fs) * 6
            var seed: UInt64 = 0xC0FFEE
            let noise: [Float] = (0..<n).map { _ in
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                return Float(Double(seed >> 11) / Double(1 << 53) - 0.5) * 0.2
            }
            let zeros = [Float](repeating: 0, count: n)
            var on = flatParams(); on.stereoMode = Int32(TB_STEREO_HEADPHONES.rawValue)
            on.sceneAmount = Float(ProcessInfo.processInfo.environment["SCENE_AMOUNT"].flatMap(Double.init) ?? 1)
            var off = on; off.sceneAmount = 0
            let (cl, cr) = run(on, l: noise, r: noise), (ol, or) = run(off, l: noise, r: noise)
            let centred = cl == ol && cr == or
            // one ear's third-octave spectrum (LTAS sums the two channels, so give it that ear twice)
            func ear(_ x: [Float]) -> [Double] {
                var y = [Float](repeating: 0, count: 2 * (x.count - Int(fs)))
                for i in 0..<(x.count - Int(fs)) { y[2 * i] = x[Int(fs) + i]; y[2 * i + 1] = x[Int(fs) + i] }
                return SpectrumAnalyzer.bands(LTAS.of(y, sampleRate: fs), sampleRate: fs, centers: EQBank.centers.filter { $0 >= 100 && $0 <= 16000 })
            }
            let (hl, hr) = run(on, l: noise, r: zeros), (hl0, _) = run(off, l: noise, r: zeros)
            let dev = zip(ear(hl), ear(hl0)).map { abs($0 - $1) }.max() ?? 99
            // wide mixes: independent noise in each ear (the widest real content), and a typical wide mix (side
            // 8 dB under mid); each ear against scene off. Music on real tracks is checked by tools/survey.py.
            var seed2: UInt64 = 0xBADC0DE
            let other: [Float] = (0..<n).map { _ in
                seed2 = seed2 &* 6364136223846793005 &+ 1442695040888963407
                return Float(Double(seed2 >> 11) / Double(1 << 53) - 0.5) * 0.2
            }
            let ks: Float = pow(10, -8 / 20)
            let wl = zip(noise, other).map { $0 + ks * $1 }, wr = zip(noise, other).map { $0 - ks * $1 }
            var wide = 0.0
            for (a, b) in [(noise, other), (wl, wr)] {
                let (pl, pr) = run(on, l: a, r: b), (ql, qr) = run(off, l: a, r: b)
                wide = max(wide, zip(ear(pl), ear(ql)).map { abs($0 - $1) }.max() ?? 99,
                           zip(ear(pr), ear(qr)).map { abs($0 - $1) }.max() ?? 99)
            }
            let left = 20 * log10(rms(hl[(n / 3)...]) / max(rms(hr[(n / 3)...]), 1e-12))
            let farEar = 20 * log10(max(rms(hr[(n / 3)...]), 1e-12) / rms(hl[(n / 3)...]))
            let (ul, _) = run(on, l: Array(noise[0..<9600]), r: Array(noise[0..<9600]), fs: 96000)
            let (uo, _) = run(off, l: Array(noise[0..<9600]), r: Array(noise[0..<9600]), fs: 96000)
            let (u2, _) = run(on, l: Array(noise[0..<9600]), r: Array(zeros[0..<9600]), fs: 96000)
            let (u3, _) = run(off, l: Array(noise[0..<9600]), r: Array(zeros[0..<9600]), fs: 96000)
            // the 44.1 kHz table: centre exact, hard left still left and the scene actually on
            let m = 44100 * 2
            let (kl, kr) = run(on, l: Array(noise[0..<m]), r: Array(noise[0..<m]), fs: 44100)
            let (kl0, kr0) = run(off, l: Array(noise[0..<m]), r: Array(noise[0..<m]), fs: 44100)
            let (ql, qr) = run(on, l: Array(noise[0..<m]), r: Array(zeros[0..<m]), fs: 44100)
            let k44 = kl == kl0 && kr == kr0 && 20 * log10(rms(ql[(m / 3)...]) / max(rms(qr[(m / 3)...]), 1e-12)) > 6
                && rms(qr[(m / 3)...]) > 1e-4
            check("scene: centre bit-exact per ear, hard-left and wide mixes keep their timbre per ear, still left, 44.1 kHz too, unknown rate off",
                  centred && dev < 0.6 && wide < 0.6 && left > 6 && k44 && ul == uo && u2 == u3,
                  String(format: "centre %@, hard left: own ear max %.2f dB (1/3 oct), far ear %.1f dB below; wide mixes: each ear max %.2f dB",
                         centred ? "exact" : "CHANGED", dev, -farEar, wide))
        }

        // 25. Virtual speakers (listening tests): the left channel reaches the left ear first and louder, the right
        //     ear later and darker; a centred signal stays centred. Catches a mirrored setup.
        do {
            let rate = 48000.0, len = Int(rate) * 2
            var seed: UInt64 = 7
            var left = [Float](repeating: 0, count: 2 * len), centre = left
            for i in 0..<len {
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                let v = Float(Double(seed >> 11) / Double(1 << 53) - 0.5) * 0.3
                left[2 * i] = v
                centre[2 * i] = v; centre[2 * i + 1] = v
            }
            func energy(_ y: [Float], _ ch: Int) -> Double {
                var e = 0.0
                for i in (len / 4)..<len { e += Double(y[2 * i + ch]) * Double(y[2 * i + ch]) }
                return 10 * log10(max(e, 1e-20))
            }
            func lag(_ y: [Float]) -> Int {          // where the right ear best matches the left (frames)
                var best = 0, bestC = -Double.infinity
                for k in -48...48 {
                    var c = 0.0
                    for i in stride(from: len / 4, to: len - 64, by: 3) { c += Double(y[2 * i]) * Double(y[2 * (i + k) + 1]) }
                    if c > bestC { bestC = c; best = k }
                }
                return best
            }
            do {
                let yl = try Binaural.renderRaw(left, rate: rate, angle: 30, room: 0, algorithm: .auto)
                let yc = try Binaural.renderRaw(centre, rate: rate, angle: 30, room: 0, algorithm: .auto)
                let ild = energy(yl, 0) - energy(yl, 1), itd = lag(yl)
                let centred = abs(energy(yc, 0) - energy(yc, 1))
                check("virtual speakers: left channel louder and earlier in the left ear, centre centred",
                      ild > 2 && itd > 0 && itd < 40 && centred < 1,
                      String(format: "left: ears differ %.1f dB, right ear %d frames later; centre: ears differ %.2f dB", ild, itd, centred))
            } catch {
                check("virtual speakers render", false, "\(error)")
            }
        }

        print(failures == 0 ? "selftest: all passed" : "selftest: \(failures) failed")
        return failures == 0 ? 0 : 1
    }
}
