import AVFoundation
import Foundation

/// Runs a file through exactly the same engine and composer the live app uses. For A/B listening and checks.
///   Timbre --render in.mp3 out.wav [--kind laptop] [--mode music] [--bass 0.3] [--clarity 0.2] [--space 0.4]
///          [--energy 0.3] [--volume-db -20] [--start 30] [--seconds 30] [--ab] [--adaptive]
///          [--set vb=0,hpf=40,amb=0]  (tuning experiments, see Overrides.keys)
struct OfflineRender {
    struct Report {
        var inLUFS = 0.0, outLUFS = 0.0, inPeak = 0.0, outPeak = 0.0, minLimiterDb = 0.0
        var realtimeFactor = 0.0, seconds = 0.0, finalTrim = 0.0, heavyLimitShare = 0.0, boostScale = 1.0
        var badges: [String] = []
        var tuning: Tuning?
        /// The last third of the file, after the auto level has settled.
        var tailLimiterDb = 0.0, tailHeavyShare = 0.0, headroomDb = 0.0
        var peakTrim = -99.0          // the highest auto-level trim of the render
        /// The output lags the input by this many frames (the limiter look-ahead).
        var latencyFrames = 0
    }

    var settings: DeviceSettings
    var mode: SoundMode = .music
    var style: TonalBalancer.Style = .balanced      // the track balance's target, in the app chosen by the genre
    var volumeDb: Double?
    /// The auto level's trim at the start (the app starts a device from its last one); 0 is a cold start.
    var startTrimDb = 0.0
    var noise = 0.0              // 0...1 ambient noise factor, as the microphone feature would set it
    var adaptive = false
    var enabled = true
    var debug = false
    /// Tuning experiments: replaces composer outputs after every compose (see `Overrides.keys`).
    var overrides: [String: Double] = [:]

    enum Overrides {
        static let keys = ["hpf", "vb", "vbhz", "ex", "exhz", "width", "spatial", "amb", "comp", "eq", "spread", "spreadus", "spreadg",
                           "sub", "lowmid", "air", "scene", "body", "pres"]
        /// sub / lowmid / air (dB) add broad tone shapes to the curve: low shelf 70 Hz, bell 300 Hz, high shelf 10 kHz.
        /// body / pres (dB): a bell at 110 Hz that adds nothing below 65 Hz (where built-in woofers stop), a bell at 3 kHz.
        static func apply(_ o: [String: Double], to t: inout Tuning, sampleRate fs: Double) {
            guard !o.isEmpty else { return }
            var p = t.params
            if ["sub", "lowmid", "air", "body", "pres"].contains(where: { o[$0] != nil }) {
                let tone = Curve.lowShelf(70, o["sub"] ?? 0) + Curve.bell(300, octaves: 1.2, o["lowmid"] ?? 0)
                    + Curve.highShelf(10000, o["air"] ?? 0)
                    + Curve.bell(110, octaves: 1.5, o["body"] ?? 0).noBoostBelow(65) + Curve.bell(3000, octaves: 1.6, o["pres"] ?? 0)
                t.curveL += tone
                t.curveR += tone
                let gl = EQBank.fit(t.curveL, sampleRate: fs), gr = EQBank.fit(t.curveR, sampleRate: fs)
                Composer.setBands(&p, EQBank.centers.enumerated().map { ($1, EQBank.q, gl[$0], gr[$0]) })
                let room = Float(max(0, tone.maxBoost) * 0.5)          // the same headroom rule as the composer
                p.preGainDb -= room
                p.outGainDb += room
            }
            if let v = o["hpf"] { p.hpfHz = Float(v) }
            if let v = o["vb"] { p.vbassAmount = Float(v) }
            if let v = o["vbhz"] { p.vbassHz = Float(v) }
            if let v = o["ex"] { p.exciterAmount = Float(v) }
            if let v = o["exhz"] { p.exciterHz = Float(v) }
            if let v = o["width"] { p.width = Float(v) }
            if let v = o["spatial"] { p.spatialAmount = Float(v) }
            if let v = o["scene"] { p.sceneAmount = Float(v) }
            if let v = o["amb"] { p.ambience = Float(v) }
            if let v = o["comp"] { p.compAmount = Float(v) }
            if let v = o["spread"] { p.spreadAmount = Float(v) }
            if let v = o["spreadus"] { p.spreadDelayUs = Float(v) }
            if let v = o["spreadg"] { p.spreadGain = Float(v) }
            if o["eq"] == 0 {
                // the EQ's headroom goes, the level trim stays (out = -pre + trim)
                Composer.setBands(&p, [])
                p.outGainDb += p.preGainDb
                p.preGainDb = 0
            }
            t.params = p
        }
    }

    /// Decodes a file to interleaved stereo Float at its own sample rate.
    static func load(_ url: URL, start: Double = 0, seconds: Double = 0) throws -> (samples: [Float], rate: Double) {
        let file = try AVAudioFile(forReading: url)
        let rate = file.processingFormat.sampleRate
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 2, interleaved: false)
        else { throw NSError(domain: "Timbre", code: 1) }
        let startFrame = AVAudioFramePosition(start * rate)
        if startFrame > 0 && startFrame < file.length { file.framePosition = startFrame }
        let remaining = file.length - file.framePosition
        let want = seconds > 0 ? min(AVAudioFrameCount(seconds * rate), AVAudioFrameCount(remaining)) : AVAudioFrameCount(remaining)
        guard let src = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: want) else { throw NSError(domain: "Timbre", code: 2) }
        try file.read(into: src, frameCount: want)
        let n = Int(src.frameLength)
        var out = [Float](repeating: 0, count: n * 2)
        let chans = Int(src.format.channelCount)
        if let data = src.floatChannelData {
            for i in 0..<n {
                out[2 * i] = data[0][i]
                out[2 * i + 1] = chans > 1 ? data[1][i] : data[0][i]
            }
        }
        _ = format
        return (out, rate)
    }

    /// `float`: 32-bit float samples, which keep what stands above full scale (24-bit integers otherwise).
    static func write(_ url: URL, samples: [Float], rate: Double, float: Bool = false) throws {
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 2,
                                       AVLinearPCMBitDepthKey: float ? 32 : 24, AVLinearPCMIsFloatKey: float]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let n = samples.count / 2
        guard let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(n)) else { return }
        buf.frameLength = AVAudioFrameCount(n)
        for i in 0..<n {
            buf.floatChannelData![0][i] = samples[2 * i]
            buf.floatChannelData![1][i] = samples[2 * i + 1]
        }
        try file.write(from: buf)
    }

    /// Processes interleaved stereo; returns processed interleaved stereo and a report.
    func process(_ input: [Float], rate: Double) -> (output: [Float], report: Report) {
        HRIR.installScene()
        guard let engine = tb_engine_create(rate) else { return (input, Report()) }
        defer { tb_engine_destroy(engine) }
        let frames = input.count / 2
        var ctx = TuningContext(settings: settings)
        ctx.enabled = enabled
        ctx.mode = mode == .auto ? .music : mode
        ctx.volumeDb = volumeDb
        ctx.noise = noise
        let level = AutoLevel(sampleRate: rate, speakerLowHz: Composer.meterLowHz(settings))
        level.byCentre = Composer.levelByCentre(settings)
        var peakTrim = -99.0
        let base = Composer.headroomBase(volumeDb: volumeDb, kind: settings.kind, mode: ctx.mode)
        level.reset(trim: startTrimDb - base, headroom: max(Composer.headroomSeed(kind: settings.kind), base))   // as the app starts it
        let balancer = TonalBalancer(sampleRate: rate)
        balancer.style = style
        var tuning = Composer.compose(ctx, sampleRate: rate)
        Overrides.apply(overrides, to: &tuning, sampleRate: rate)
        tb_set_params(engine, &tuning.params)

        let inMeter = LoudnessMeter(sampleRate: rate, speakerLowHz: Composer.meterLowHz(settings)), outMeter = LoudnessMeter(sampleRate: rate, speakerLowHz: Composer.meterLowHz(settings))
        inMeter.keepBlocks = true
        outMeter.keepBlocks = true
        var output = [Float](repeating: 0, count: input.count)
        var l = [Float](repeating: 0, count: 512), r = l, ol = l, or = l
        var inter = [Float](repeating: 0, count: 1024)
        var minLim = 0.0
        var limHeavy = 0, limTicks = 0
        var tailLim = 0.0, tailHeavy = 0, tailTicks = 0
        var holdLim = 0.0
        var dbgIn: Float = 0
        var sinceUpdate = 0
        let updateEvery = Int(rate / 10)
        let t0 = Date()
        var pos = 0
        while pos < frames {
            let n = min(512, frames - pos)
            for i in 0..<n { l[i] = input[2 * (pos + i)]; r[i] = input[2 * (pos + i) + 1] }
            tb_process(engine, l, r, &ol, &or, Int32(n))
            for i in 0..<n {
                output[2 * (pos + i)] = ol[i]
                output[2 * (pos + i) + 1] = or[i]
                inter[2 * i] = ol[i]
                inter[2 * i + 1] = or[i]
            }
            input.withUnsafeBufferPointer { p in
                level.pre.feed(p.baseAddress! + 2 * pos, frames: n)
                inMeter.feed(p.baseAddress! + 2 * pos, frames: n)
                if adaptive { balancer.feed(p.baseAddress! + 2 * pos, frames: n) }
            }
            inter.withUnsafeBufferPointer { p in
                level.post.feed(p.baseAddress!, frames: n)
                outMeter.feed(p.baseAddress!, frames: n)
            }
            var meters = tb_meters()
            tb_get_meters(engine, &meters)
            minLim = min(minLim, Double(meters.limGainDb))
            if debug {
                dbgIn = max(dbgIn, meters.inPeak)
                if pos % Int(rate) < 512 {
                    print(String(format: "t=%5.1f  inPeak %.3f  outPeak %.3f  lim %.1f  comp %.1f  trim %+.2f  scale %.2f  pre %.2f out %.2f",
                                 Double(pos) / rate, dbgIn, meters.outPeak, holdLim, meters.compGainDb, level.trimDb, level.boostScale,
                                 tuning.params.preGainDb, tuning.params.outGainDb))
                    dbgIn = 0
                }
            }
            holdLim = min(holdLim, Double(meters.limHoldDb))
            sinceUpdate += n
            if sinceUpdate >= updateEvery {
                sinceUpdate = 0
                limTicks += 1
                if holdLim < -3 { limHeavy += 1 }
                if pos > frames * 2 / 3 {
                    tailTicks += 1
                    tailLim = min(tailLim, holdLim)
                    if holdLim < -1.5 { tailHeavy += 1 }
                }
                var changed = level.update(target: tuning.levelTargetDb, limiterDb: holdLim, wet: Double(meters.wetMix),
                                           headroomCap: Composer.headroomCap(volumeDb: volumeDb, kind: settings.kind, mode: ctx.mode),
                                           headroomBase: base, programme: Double(meters.progMix))
                holdLim = 0
                peakTrim = max(peakTrim, level.trimDb)
                if adaptive, balancer.update(content: .music, dt: 0.1) { changed = true }
                if changed {
                    ctx.levelTrimDb = level.trimDb
                    ctx.boostScale = level.boostScale
                    ctx.adaptive = balancer.curve
                    tuning = Composer.compose(ctx, sampleRate: rate)
                    Overrides.apply(overrides, to: &tuning, sampleRate: rate)
                    tb_set_params(engine, &tuning.params)
                }
            }
            pos += n
        }
        let elapsed = Date().timeIntervalSince(t0)
        var rep = Report()
        rep.seconds = Double(frames) / rate
        rep.realtimeFactor = rep.seconds / max(elapsed, 1e-6)
        rep.inLUFS = inMeter.integrated
        rep.outLUFS = outMeter.integrated
        rep.inPeak = Double(input.map { abs($0) }.max() ?? 0)
        rep.outPeak = Double(output.map { abs($0) }.max() ?? 0)
        rep.minLimiterDb = minLim
        rep.heavyLimitShare = Double(limHeavy) / Double(max(limTicks, 1))
        rep.finalTrim = level.trimDb
        rep.peakTrim = max(peakTrim, level.trimDb)
        rep.boostScale = level.boostScale
        rep.headroomDb = level.headroomDb
        rep.badges = tuning.badges
        rep.tuning = tuning
        rep.tailLimiterDb = tailLim
        rep.tailHeavyShare = Double(tailHeavy) / Double(max(tailTicks, 1))
        rep.latencyFrames = Int(tb_engine_latency(engine))
        return (output, rep)
    }
}
