import Foundation

/// Reference measurements for offline checks and blind A/B files (not used in the live audio path).
/// Interleaved stereo Float everywhere.
enum Measure {
    /// Integrated loudness per ITU-R BS.1770-4: K-weighting, 400 ms blocks every 100 ms (75 % overlap),
    /// absolute gate -70 LUFS, relative gate -10 LU. -inf (as -200) for silence.
    static func lufs(_ x: [Float], rate: Double) -> Double {
        var fl = Biquad.kWeighting(rate), fr = Biquad.kWeighting(rate)
        let frames = x.count / 2
        let hop = max(1, Int((0.1 * rate).rounded()))
        let steps = frames / hop
        guard steps >= 4 else { return -200 }
        var sq = [Double](repeating: 0, count: steps)
        for s in 0..<steps {
            var acc = 0.0
            for i in (s * hop)..<((s + 1) * hop) {
                let l = fl[1].process(fl[0].process(Double(x[2 * i])))
                let r = fr[1].process(fr[0].process(Double(x[2 * i + 1])))
                acc += l * l + r * r
            }
            sq[s] = acc
        }
        var blocks: [Double] = []
        for b in 0...(steps - 4) { blocks.append((sq[b] + sq[b + 1] + sq[b + 2] + sq[b + 3]) / Double(4 * hop)) }
        func loud(_ ms: Double) -> Double { -0.691 + 10 * log10(max(ms, 1e-20)) }
        let abs = blocks.filter { loud($0) > -70 }
        guard !abs.isEmpty else { return -200 }
        let rel = loud(abs.reduce(0, +) / Double(abs.count)) - 10
        let gated = abs.filter { loud($0) > rel }
        guard !gated.isEmpty else { return -200 }
        return loud(gated.reduce(0, +) / Double(gated.count))
    }

    /// True peak (linear): the largest of the samples and of a 4x windowed-sinc interpolation between them.
    /// Within about 0.1 dB of the BS.1770 meter on music.
    static func truePeak(_ x: [Float]) -> Float {
        let frames = x.count / 2
        let reach = 6                                  // samples on each side of the interpolated point
        var phases: [[Float]] = []
        for k in 1..<4 {
            let f = Double(k) / 4
            var h: [Float] = []
            for m in (-reach + 1)...reach {
                let t = f - Double(m)
                let sinc = t == 0 ? 1 : sin(Double.pi * t) / (Double.pi * t)
                let w = 0.5 + 0.5 * cos(Double.pi * t / (Double(reach) + 0.5))
                h.append(Float(sinc * w))
            }
            phases.append(h)
        }
        var peak: Float = 0
        x.withUnsafeBufferPointer { p in
            for i in 0..<p.count { peak = max(peak, abs(p[i])) }
            guard frames > 2 * reach else { return }
            for ch in 0..<2 {
                for n in (reach - 1)..<(frames - reach) {
                    for h in phases {
                        var y: Float = 0
                        var j = 0
                        for m in (-reach + 1)...reach {
                            y += p[2 * (n + m) + ch] * h[j]
                            j += 1
                        }
                        peak = max(peak, abs(y))
                    }
                }
            }
        }
        return peak
    }

    /// Mid (L+R)/2 and side (L-R)/2, each as interleaved stereo with the same signal in both channels, so the
    /// mono-summing spectrum helpers see exactly that component.
    static func midSide(_ x: [Float]) -> (mid: [Float], side: [Float]) {
        var m = [Float](repeating: 0, count: x.count), s = m
        for i in 0..<(x.count / 2) {
            let a = 0.5 * (x[2 * i] + x[2 * i + 1]), b = 0.5 * (x[2 * i] - x[2 * i + 1])
            m[2 * i] = a; m[2 * i + 1] = a
            s[2 * i] = b; s[2 * i + 1] = b
        }
        return (m, s)
    }

    /// Mean power of side over mid, dB (how wide the whole signal is).
    static func sideToMidDb(_ x: [Float]) -> Double {
        var pm = 0.0, ps = 0.0
        for i in 0..<(x.count / 2) {
            let a = Double(x[2 * i] + x[2 * i + 1]), b = Double(x[2 * i] - x[2 * i + 1])
            pm += a * a; ps += b * b
        }
        return 10 * log10(max(ps, 1e-20) / max(pm, 1e-20))
    }

    static func db(_ lin: Float) -> Double { 20 * log10(max(Double(lin), 1e-10)) }
}
