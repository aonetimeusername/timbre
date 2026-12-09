import AVFoundation
import Foundation

/// Offline "two speakers in front of you" for headphones, on Apple's own spatial renderer (AVAudioEnvironmentNode,
/// the AUSpatialMixer behind it): the left and right channels become two point sources at -angle and +angle,
/// 1 m away at ear height, so each ear hears both with the head's delay and colour. For listening tests (--speakers);
/// the live app does not use it yet.
enum Binaural {
    enum Algorithm: String, CaseIterable {
        case auto              // what the system picks for headphones (its best spatial renderer)
        case hrtfhq            // the classic high-quality HRTF
        case sphericalhead     // a simple head model, cheaper and less coloured

        var avValue: AVAudio3DMixingRenderingAlgorithm {
            switch self {
            case .auto: return .auto
            case .hrtfhq: return .HRTFHQ
            case .sphericalhead: return .sphericalHead
            }
        }
    }

    enum Failure: Error, CustomStringConvertible {
        case format, engine(String)
        var description: String {
            switch self {
            case .format: return "binaural: no float format at this rate"
            case .engine(let m): return "binaural: \(m)"
            }
        }
    }

    /// Interleaved stereo in, interleaved stereo out, same length and rate. `room` 0…1 adds Apple's small-room
    /// reverb to both sources. `frontalEQ` 0…1 removes that much of the renderer's own colour, measured on a
    /// centred signal (1 = a centred voice keeps its exact timbre; only the spatial cues change). The result keeps
    /// the input's loudness (BS.1770) and never goes over 0 dBFS.
    static func render(_ x: [Float], rate: Double, angle: Double = 30, room: Double = 0,
                       algorithm: Algorithm = .auto, frontalEQ: Double = 1) throws -> [Float] {
        var y = try renderRaw(x, rate: rate, angle: angle, room: room, algorithm: algorithm)
        if frontalEQ > 0 {
            let fix = try colour(rate: rate, angle: angle, room: room, algorithm: algorithm) * (-min(frontalEQ, 1))
            y = equalize(y, curve: fix, rate: rate)
        }
        // same loudness as what came in, and no overs
        let lx = Measure.lufs(x, rate: rate), ly = Measure.lufs(y, rate: rate)
        var g = ly > -150 && lx > -150 ? Float(pow(10, (lx - ly) / 20)) : 1
        let pk = (y.map { abs($0) }.max() ?? 0) * g
        if pk > 0.999 { g *= 0.999 / pk }
        return y.map { $0 * g }
    }

    /// The renderer's response to a centred (L = R) signal, dB on the curve grid, smoothed to 1/3 octave,
    /// relative to its 500 Hz – 2 kHz average, within ±12 dB.
    static func colour(rate: Double, angle: Double, room: Double, algorithm: Algorithm) throws -> Curve {
        var seed: UInt64 = 0x2545F4914F6CDD1D
        let n = Int(rate * 8)
        var noise = [Float](repeating: 0, count: 2 * n)
        for i in 0..<n {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let v = Float(Double(seed >> 11) / Double(1 << 53) - 0.5) * 0.5
            noise[2 * i] = v; noise[2 * i + 1] = v
        }
        let out = try renderRaw(noise, rate: rate, angle: angle, room: room, algorithm: algorithm)
        let centers = EQBank.centers
        let bi = SpectrumAnalyzer.bands(LTAS.of(noise, sampleRate: rate), sampleRate: rate, centers: centers, fraction: 1.0 / 3.0)
        let bo = SpectrumAnalyzer.bands(LTAS.of(out, sampleRate: rate), sampleRate: rate, centers: centers, fraction: 1.0 / 3.0)
        let resp = zip(bo, bi).map { $0 - $1 }
        let mid = zip(centers, resp).filter { $0.0 >= 500 && $0.0 <= 2000 }.map(\.1)
        let ref = mid.reduce(0, +) / Double(max(mid.count, 1))
        return Curve.points(zip(centers, resp).map { ($0, min(max($1 - ref, -12), 12)) })
    }

    /// Runs the curve through the app's own 31-band EQ (fitted the same way), latency removed, no limiting.
    static func equalize(_ x: [Float], curve: Curve, rate: Double) -> [Float] {
        guard let e = tb_engine_create(rate) else { return x }
        defer { tb_engine_destroy(e) }
        var p = tb_params()
        tb_params_default(&p)
        p.ceilingDb = 0
        p.preGainDb = -18                   // room for any boost; the caller sets the level afterwards
        let g = EQBank.fit(curve, sampleRate: rate)
        Composer.setBands(&p, EQBank.centers.enumerated().map { ($1, EQBank.q, g[$0], g[$0]) })
        tb_set_params(e, &p)
        // half a second of silence first: the engine starts in its bypass crossfade, which would let the
        // unattenuated input through
        let frames = x.count / 2, lead = Int(rate / 2), lat = Int(tb_engine_latency(e)) + lead
        var l = [Float](repeating: 0, count: frames + lat), r = l
        for i in 0..<frames { l[lead + i] = x[2 * i]; r[lead + i] = x[2 * i + 1] }
        var ol = l, or = r
        var pos = 0
        while pos < l.count {
            let k = min(512, l.count - pos)
            l.withUnsafeBufferPointer { lp in r.withUnsafeBufferPointer { rp in
                ol.withUnsafeMutableBufferPointer { op in or.withUnsafeMutableBufferPointer { orp in
                    tb_process(e, lp.baseAddress! + pos, rp.baseAddress! + pos, op.baseAddress! + pos, orp.baseAddress! + pos, Int32(k))
                } }
            } }
            pos += k
        }
        var y = [Float](repeating: 0, count: 2 * frames)
        for i in 0..<frames { y[2 * i] = ol[i + lat]; y[2 * i + 1] = or[i + lat] }
        return y
    }

    /// Apple's renderer as it is, no level or colour correction.
    static func renderRaw(_ x: [Float], rate: Double, angle: Double, room: Double,
                          algorithm: Algorithm) throws -> [Float] {
        let frames = x.count / 2
        guard frames > 0 else { return x }
        guard let mono = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
              let stereo = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2) else { throw Failure.format }
        let engine = AVAudioEngine()
        let env = AVAudioEnvironmentNode()
        let players = [AVAudioPlayerNode(), AVAudioPlayerNode()]
        engine.attach(env)
        for p in players { engine.attach(p); engine.connect(p, to: env, format: mono) }
        engine.connect(env, to: engine.mainMixerNode, format: stereo)
        do {
            try engine.enableManualRenderingMode(.offline, format: stereo, maximumFrameCount: 4096)
        } catch { throw Failure.engine("manual rendering: \(error)") }

        env.outputType = .headphones
        env.listenerPosition = AVAudio3DPoint(x: 0, y: 0, z: 0)
        env.listenerAngularOrientation = AVAudio3DAngularOrientation(yaw: 0, pitch: 0, roll: 0)
        env.distanceAttenuationParameters.distanceAttenuationModel = .inverse
        env.distanceAttenuationParameters.referenceDistance = 1          // at 1 m: no distance loss
        env.distanceAttenuationParameters.rolloffFactor = 0
        env.reverbParameters.enable = room > 0
        if room > 0 {
            env.reverbParameters.loadFactoryReverbPreset(.smallRoom)
            env.reverbParameters.level = 0
        }
        let rad = angle * Double.pi / 180
        for (k, p) in players.enumerated() {
            let side: Double = k == 0 ? -1 : 1
            p.renderingAlgorithm = algorithm.avValue
            p.sourceMode = .pointSource
            // listener looks down -z, +x is to the right
            p.position = AVAudio3DPoint(x: Float(side * sin(rad)), y: 0, z: Float(-cos(rad)))
            p.reverbBlend = Float(min(max(room, 0), 1))
        }

        // the two channels as mono buffers
        let bufs = try (0..<2).map { ch -> AVAudioPCMBuffer in
            guard let b = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: AVAudioFrameCount(frames)) else { throw Failure.format }
            b.frameLength = AVAudioFrameCount(frames)
            let d = b.floatChannelData![0]
            for i in 0..<frames { d[i] = x[2 * i + ch] }
            return b
        }
        do { try engine.start() } catch { throw Failure.engine("start: \(error)") }
        for (p, b) in zip(players, bufs) { p.scheduleBuffer(b, at: nil) }
        for p in players { p.play() }

        guard let out = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 4096) else { throw Failure.format }
        var y = [Float](repeating: 0, count: 2 * frames)
        var done = 0
        while done < frames {
            let want = AVAudioFrameCount(min(4096, frames - done))
            let status: AVAudioEngineManualRenderingStatus
            do { status = try engine.renderOffline(want, to: out) } catch { throw Failure.engine("render: \(error)") }
            guard status == .success else { throw Failure.engine("render status \(status.rawValue)") }
            let n = Int(out.frameLength)
            let l = out.floatChannelData![0], r = out.floatChannelData![1]
            for i in 0..<n where done + i < frames {
                y[2 * (done + i)] = l[i]
                y[2 * (done + i) + 1] = r[i]
            }
            done += n
            if n == 0 { break }
        }
        engine.stop()
        return y
    }
}
