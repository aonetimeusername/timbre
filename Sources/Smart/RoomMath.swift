import Accelerate
import Foundation

/// Room / speaker measurement with the built-in microphone: an exponential sweep, compared in 1/12-octave band
/// powers against the same sweep made at the microphone's rate. Magnitude only, so the unknown delay of
/// Bluetooth speakers and different sample rates do not matter. Pure maths, tested with a synthetic room.
enum RoomMath {
    static let sweepLow = 30.0, sweepHigh = 16000.0, sweepSeconds = 4.0, sweepLevelDb = -12.0
    static let preRoll = 0.5, tail = 1.5
    static var captureSeconds: Double { preRoll + sweepSeconds + tail }

    enum Failure: LocalizedError {
        case clipping, tooQuiet, inconsistent, noMicrophone
        var errorDescription: String? {
            switch self {
            case .clipping: return tr("The microphone overloaded. Turn the volume down a little and try again.",
                                      "Микрофон перегрузился. Убавьте громкость немного и попробуйте снова.")
            case .tooQuiet: return tr("The sweep was too quiet against the noise around. Turn the volume up or make it quieter in the room.",
                                      "Сигнал утонул в шуме вокруг. Сделайте погромче или потише в комнате.")
            case .inconsistent: return tr("The three sweeps disagree (talking, moving?). Try again in silence.",
                                          "Три замера не сходятся (разговор, шаги?). Попробуйте ещё раз в тишине.")
            case .noMicrophone: return tr("This Mac has no built-in microphone.", "У этого Mac нет встроенного микрофона.")
            }
        }
    }

    /// Exponential sine sweep with short fades, mono.
    static func sweep(rate fs: Double) -> [Float] {
        let n = Int(sweepSeconds * fs)
        let L = sweepSeconds / log(sweepHigh / sweepLow)
        let amp = pow(10, sweepLevelDb / 20)
        let fadeIn = Int(0.02 * fs), fadeOut = Int(0.06 * fs)
        var out = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let t = Double(i) / fs
            var g = amp
            if i < fadeIn { g *= 0.5 - 0.5 * cos(Double.pi * Double(i) / Double(fadeIn)) }
            if i > n - fadeOut { g *= 0.5 - 0.5 * cos(Double.pi * Double(n - i) / Double(fadeOut)) }
            out[i] = Float(g * sin(2 * Double.pi * sweepLow * L * (exp(t / L) - 1)))
        }
        return out
    }

    /// Band power on the 1/12-octave grid (unwindowed, zero-padded FFT of the whole signal).
    static func bandPowers(_ x: [Float], rate fs: Double) -> [Double] {
        var n = 1
        while n < x.count { n <<= 1 }
        let log2n = vDSP_Length(log2(Double(n)))
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return [] }
        defer { vDSP_destroy_fftsetup(setup) }
        var buf = x + [Float](repeating: 0, count: n - x.count)
        var re = [Float](repeating: 0, count: n / 2), im = re, pw = re
        re.withUnsafeMutableBufferPointer { rp in
            im.withUnsafeMutableBufferPointer { ip in
                var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                buf.withUnsafeMutableBufferPointer { bp in
                    bp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) { vDSP_ctoz($0, 2, &split, 1, vDSP_Length(n / 2)) }
                }
                vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                vDSP_zvmags(&split, 1, &pw, 1, vDSP_Length(n / 2))
            }
        }
        // cumulative sum for fast band sums
        var cum = [Double](repeating: 0, count: n / 2 + 1)
        for i in 0..<(n / 2) { cum[i + 1] = cum[i] + Double(pw[i]) }
        let binHz = fs / Double(n)
        return Grid.freqs.map { f in
            let lo = max(1, Int((f * pow(2, -1.0 / 24) / binHz).rounded(.down)))
            let hi = min(n / 2, max(lo + 1, Int((f * pow(2, 1.0 / 24) / binHz).rounded(.up))))
            return (cum[hi] - cum[lo]) / Double(n) / Double(n)
        }
    }

    struct Measurement {
        var response: Curve           // dB, 0 = the 300 Hz – 3 kHz average
        var valid: [Bool]             // per grid point: enough signal over the noise, inside the sweep
        var quality: Double           // 0...1
    }

    /// `captures`: microphone recordings of the sweep (each `captureSeconds` long); `noise`: the same length of
    /// silence. All at `rate`.
    static func measure(captures: [[Float]], noise: [Float], rate fs: Double) throws -> Measurement {
        guard !captures.isEmpty else { throw Failure.tooQuiet }
        for c in captures where (c.map { abs($0) }.max() ?? 0) > 0.97 { throw Failure.clipping }
        let ref = bandPowers(sweep(rate: fs), rate: fs)
        let pn = bandPowers(noise, rate: fs)
        let pcs = captures.map { bandPowers($0, rate: fs) }
        let per: [[Double]] = pcs.map { pc in
            (0..<Grid.count).map { i in 10 * log10(max(pc[i] - pn[i], pc[i] * 1e-4, 1e-20) / max(ref[i], 1e-20)) }
        }
        let snr: [Double] = (0..<Grid.count).map { i in
            let pc = pcs.map { $0[i] }.reduce(0, +) / Double(pcs.count)
            return 10 * log10(max(pc, 1e-20) / max(pn[i], 1e-20))
        }
        var valid = (0..<Grid.count).map { i in Grid.freqs[i] >= sweepLow * 1.1 && Grid.freqs[i] <= sweepHigh * 0.95 && snr[i] > 10 }
        let midSnr = zip(Grid.freqs, snr).filter { $0.0 >= 200 && $0.0 <= 4000 }.map { $0.1 }.sorted()
        if midSnr.isEmpty || midSnr[midSnr.count / 2] < 12 { throw Failure.tooQuiet }

        // median over the sweeps, spread for the quality score
        var med = [Double](repeating: 0, count: Grid.count)
        var spread = 0.0, spreadN = 0.0
        for i in 0..<Grid.count {
            let v = per.map { $0[i] }.sorted()
            med[i] = v[v.count / 2]
            if valid[i], Grid.freqs[i] >= 100, Grid.freqs[i] <= 8000, v.count > 1 {
                let mean = v.reduce(0, +) / Double(v.count)
                spread += sqrt(v.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(v.count)); spreadN += 1
            }
        }
        let avgSpread = spreadN > 0 ? spread / spreadN : 0
        if avgSpread > 4 { throw Failure.inconsistent }
        let quality = min(max(1 - (avgSpread - 0.5) / 3, 0), 1)

        // fill invalid points from the nearest valid one, smooth to 1/6 octave, normalise to the midrange
        guard let firstValid = valid.firstIndex(of: true), let lastValid = valid.lastIndex(of: true) else { throw Failure.tooQuiet }
        for i in 0..<Grid.count where !valid[i] {
            if i < firstValid { med[i] = med[firstValid] } else if i > lastValid { med[i] = med[lastValid] }
            else {
                var j = i
                while j < lastValid && !valid[j] { j += 1 }
                med[i] = med[j]
            }
        }
        var curve = Curve(db: med).smoothed(1)
        let mids = (0..<Grid.count).filter { Grid.freqs[$0] >= 300 && Grid.freqs[$0] <= 3000 && valid[$0] }
        let ref0 = mids.isEmpty ? 0 : mids.map { curve.db[$0] }.reduce(0, +) / Double(mids.count)
        curve = Curve(db: curve.db.map { $0 - ref0 })
        // isolated valid points between invalid ones are not trusted
        for i in 1..<(Grid.count - 1) where valid[i] && !valid[i - 1] && !valid[i + 1] { valid[i] = false }
        return Measurement(response: curve, valid: valid, quality: quality)
    }

    /// Narrow cuts for room modes below 400 Hz, a gentle ±2 dB tilt above, and where the bass ends.
    static func correction(_ m: Measurement, sampleRate fs: Double = 48000, date: Date = Date()) -> RoomCorrection {
        let r = m.response
        // where the bass ends: from 300 Hz down, the first point more than 10 dB below the midrange
        var lowLimit = 30.0
        if let i300 = Grid.freqs.firstIndex(where: { $0 >= 300 }) {
            var i = i300
            while i > 0 && m.valid[i - 1] && r.db[i - 1] > -10 { i -= 1 }
            lowLimit = Grid.freqs[i]
        }
        lowLimit = min(max(lowLimit, 30), 250)

        var residual = r
        var bells: [Bell] = []
        let region = (0..<Grid.count).filter { Grid.freqs[$0] >= max(lowLimit * 1.25, 35) && Grid.freqs[$0] <= 400 && m.valid[$0] }
        for _ in 0..<6 {
            guard let pk = region.max(by: { residual.db[$0] < residual.db[$1] }) else { break }
            let peak = residual.db[pk]
            if peak < 3 { break }
            var lo = pk, hi = pk
            while lo > 0 && residual.db[lo - 1] > peak / 2 { lo -= 1 }
            while hi < Grid.count - 1 && residual.db[hi + 1] > peak / 2 { hi += 1 }
            let bw = min(max((Grid.log2s[hi] - Grid.log2s[lo]) + 1.0 / 12, 0.1), 2)
            let q = min(max(sqrt(pow(2, bw)) / (pow(2, bw) - 1), 1), 10)
            let bell = Bell(hz: Grid.freqs[pk], q: q, db: -min(peak * 0.8, 10))
            bells.append(bell)
            residual = residual + EQBank.response(bells: [bell], sampleRate: fs)
        }
        let broad = r.smoothed(4)
        let tilt = RoomCorrection.tiltFreqs.map { f -> Double in
            guard let i = Grid.freqs.firstIndex(where: { $0 >= f }), m.valid[i] else { return 0 }
            return min(max(-0.6 * broad.db[i], -2), 2)
        }
        return RoomCorrection(date: date, bells: bells, tilt: tilt, lowLimitHz: lowLimit, measured: r, quality: m.quality)
    }
}

extension RoomMath {
    /// A made-up room for tests and previews: two bass modes, a speaker roll-off, Bluetooth-like delay, noise.
    static func syntheticCapture(rate: Double, noiseOnly: Bool, modes: [(hz: Double, q: Double, db: Double)] = [(80, 5, 7), (160, 4, 5)],
                                 rollOffHz: Double = 45, delay: Double = 0.23) -> [Float] {
        var out = [Float](repeating: 0, count: Int(captureSeconds * rate))
        if !noiseOnly {
            let s = sweep(rate: rate)
            var fl = modes.map { Biquad.peaking(rate, $0.hz, q: $0.q, db: $0.db) } + [Biquad.highPass(rate, rollOffHz), Biquad.highPass(rate, rollOffHz)]
            let d = Int((preRoll + delay) * rate)
            for i in 0..<s.count where d + i < out.count {
                var x = Double(s[i]) * 0.5
                for k in 0..<fl.count { x = fl[k].process(x) }
                out[d + i] = Float(x)
            }
        }
        for i in 0..<out.count { out[i] += Float.random(in: -1...1) * 0.0003 }
        return out
    }
}

extension Biquad {
    /// RBJ peaking EQ.
    static func peaking(_ fs: Double, _ f: Double, q: Double, db: Double) -> Biquad {
        let a = pow(10, db / 40), w0 = 2 * Double.pi * f / fs, alpha = sin(w0) / (2 * q), c = cos(w0)
        let a0 = 1 + alpha / a
        var b = Biquad()
        b.b0 = (1 + alpha * a) / a0; b.b1 = -2 * c / a0; b.b2 = (1 - alpha * a) / a0
        b.a1 = -2 * c / a0; b.a2 = (1 - alpha / a) / a0
        return b
    }

    /// RBJ high-pass.
    static func highPass(_ fs: Double, _ f: Double, q: Double = 0.707) -> Biquad {
        let w0 = 2 * Double.pi * f / fs, alpha = sin(w0) / (2 * q), c = cos(w0)
        let a0 = 1 + alpha
        var b = Biquad()
        b.b0 = (1 + c) / 2 / a0; b.b1 = -(1 + c) / a0; b.b2 = (1 + c) / 2 / a0
        b.a1 = -2 * c / a0; b.a2 = (1 - alpha) / a0
        return b
    }
}
