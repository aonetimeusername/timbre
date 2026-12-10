import Foundation

/// Plain biquad for analysis (not the audio thread).
struct Biquad {
    var b0 = 1.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0
    var z1 = 0.0, z2 = 0.0

    mutating func process(_ x: Double) -> Double {
        let y = b0 * x + z1
        z1 = b1 * x - a1 * y + z2
        z2 = b2 * x - a2 * y
        return y
    }

    /// BS.1770 K-weighting: head shelf + RLB high-pass.
    static func kWeighting(_ fs: Double) -> [Biquad] {
        var shelf = Biquad()
        do {
            let a = pow(10, 4.0 / 40), w0 = 2 * Double.pi * 1500 / fs, alpha = sin(w0) / (2 * (1 / sqrt(2.0)))
            let c = cos(w0), sa = 2 * sqrt(a) * alpha
            let a0 = (a + 1) - (a - 1) * c + sa
            shelf.b0 = a * ((a + 1) + (a - 1) * c + sa) / a0
            shelf.b1 = -2 * a * ((a - 1) + (a + 1) * c) / a0
            shelf.b2 = a * ((a + 1) + (a - 1) * c - sa) / a0
            shelf.a1 = 2 * ((a - 1) - (a + 1) * c) / a0
            shelf.a2 = ((a + 1) - (a - 1) * c - sa) / a0
        }
        var hp = Biquad()
        do {
            let w0 = 2 * Double.pi * 38 / fs, alpha = sin(w0) / (2 * 0.5), c = cos(w0)
            let a0 = 1 + alpha
            hp.b0 = (1 + c) / 2 / a0
            hp.b1 = -(1 + c) / a0
            hp.b2 = (1 + c) / 2 / a0
            hp.a1 = -2 * c / a0
            hp.a2 = (1 - alpha) / a0
        }
        return [shelf, hp]
    }
}

/// K-weighted loudness: a smoothed short-term value for live use and gated integrated loudness for reports.
final class LoudnessMeter {
    private var filters: [[Biquad]]
    private let fs: Double
    private var ema = 0.0
    private let k: Double
    private var blockSum = 0.0
    private var blockCount = 0
    private let blockLen: Int
    private(set) var blocks: [Double] = []      // mean square per 400 ms block (integrated)
    var keepBlocks = false
    /// Measure the centre of the image (L+R) alone: what a widener adds at the sides then does not count.
    var centre = false

    /// `speakerLowHz`: measure "as heard" on a small speaker, ignoring bass it cannot play.
    init(sampleRate: Double, tau: Double = 1.5, speakerLowHz: Double = 0) {
        fs = sampleRate
        var chain = Biquad.kWeighting(sampleRate)
        if speakerLowHz > 0 {
            var hp = Biquad()
            let w0 = 2 * Double.pi * speakerLowHz / sampleRate, alpha = sin(w0) / (2 * 0.7071), c = cos(w0), a0 = 1 + alpha
            hp.b0 = (1 + c) / 2 / a0; hp.b1 = -(1 + c) / a0; hp.b2 = (1 + c) / 2 / a0
            hp.a1 = -2 * c / a0; hp.a2 = (1 - alpha) / a0
            chain[1] = hp      // replaces the 38 Hz RLB high-pass
        }
        filters = [chain, chain]
        k = 1 - exp(-1 / (tau * sampleRate))
        blockLen = Int(0.4 * sampleRate)
    }

    /// Interleaved stereo.
    func feed(_ x: UnsafePointer<Float>, frames: Int) {
        for i in 0..<frames {
            var l = Double(x[2 * i]), r = Double(x[2 * i + 1])
            if centre { l = (l + r) / 2; r = l }
            l = filters[0][1].process(filters[0][0].process(l))
            r = filters[1][1].process(filters[1][0].process(r))
            let ms = l * l + r * r
            ema += (ms - ema) * k
            if keepBlocks {
                blockSum += ms
                blockCount += 1
                if blockCount >= blockLen {
                    blocks.append(blockSum / Double(blockCount))
                    blockSum = 0
                    blockCount = 0
                }
            }
        }
    }

    /// Short-term loudness, LUFS.
    var shortTerm: Double { -0.691 + 10 * log10(max(ema, 1e-12)) }

    /// Gated integrated loudness (BS.1770-4: absolute -70 LUFS, relative -10 LU), LUFS.
    var integrated: Double {
        func lufs(_ ms: Double) -> Double { -0.691 + 10 * log10(max(ms, 1e-12)) }
        let abs = blocks.filter { lufs($0) > -70 }
        guard !abs.isEmpty else { return -70 }
        let gate = lufs(abs.reduce(0, +) / Double(abs.count)) - 10
        let rel = abs.filter { lufs($0) > gate }
        guard !rel.isEmpty else { return -70 }
        return lufs(rel.reduce(0, +) / Double(rel.count))
    }
}

/// Keeps "processed minus original" loudness at a target, so better never secretly means just louder.
final class AutoLevel {
    let pre: LoudnessMeter
    let post: LoudnessMeter
    private(set) var trimDb = 0.0
    private(set) var measuredDiff = 0.0
    /// 0...1: how much of the enhancement the music has headroom for.
    private(set) var boostScale = 1.0
    /// How far the processed level sits below the target to make room for the enhancement (dB, >= 0).
    private(set) var headroomDb = 0.0
    private var restTicks = 0

    init(sampleRate: Double, speakerLowHz: Double = 0) {
        pre = LoudnessMeter(sampleRate: sampleRate, speakerLowHz: speakerLowHz)
        post = LoudnessMeter(sampleRate: sampleRate, speakerLowHz: speakerLowHz)
    }

    /// Hold the level of the centre instead of the whole loudness. A wider image adds loudness at the sides, and
    /// matching the whole takes it back from the centre: on a wide mix the voice and the bass came out 1.5-3 dB
    /// lower, which closed headphones play as a squeezed bass.
    var byCentre = false { didSet { pre.centre = byCentre; post.centre = byCentre } }

    /// Starts from a known state: the last trim and the room already made (carried over a rebuild, or a seed).
    func reset(trim: Double = 0, headroom: Double = 0) { trimDb = trim; headroomDb = max(headroom, 0) }

    /// Sound is back after a break (2 s or more of silence or of no audio at all). A raise of the trim is stale by
    /// then: what comes next may be a loud master, and one that started at +12 dB met 11-15 dB of limiting.
    /// Returns the raise it dropped, 0 if there was none.
    func resumed() -> Double {
        guard trimDb > 0 else { return 0 }
        let was = trimDb
        trimDb = 0
        return was
    }

    /// Deepest limiter gain reduction over the last ~2 s (dB, <= 0).
    private var limWindow: [Double] = []
    private(set) var limiterRecent = 0.0
    private var raiseHold = 0           // update ticks left in which the trim may only go down

    /// Call ~10 times a second with the limiter's deepest reduction since the last call. `headroomCap`: how much
    /// quieter than the target the processed sound may get to make room (the device volume has room above it).
    /// `headroomBase`: the part of it kept ready at all times, for a sound known to need it on any loud master.
    /// Returns true when the trim moved enough to send new parameters.
    /// `programme`: 0 while the engine keeps the programme silent (listen-only, a test signal): the output then says
    /// nothing about the trim, and following it raised the trim to +12 dB while the input played on.
    func update(target: Double, limiterDb: Double, wet: Double, headroomCap: Double = 0, headroomBase: Double = 0,
                programme: Double = 1) -> Bool {
        limWindow.append(limiterDb)
        if limWindow.count > 20 { limWindow.removeFirst() }
        limiterRecent = limWindow.min() ?? 0
        let p = pre.shortTerm, q = post.shortTerm
        // once the programme is back the output meter needs about 3 s to catch up with the input one, which never
        // stopped; until then a low reading is no reason to raise the trim
        if programme <= 0.99 { raiseHold = 30 }
        guard p > -50, q > -70, wet > 0.99, programme > 0.99 else { return false }
        // A busy limiter means this master has no headroom. Give up extra loudness first (down to -1 dB),
        // then shrink the enhancement boosts; give both back slowly once there is room again.
        measuredDiff = q - p
        var scaleChanged = false
        var step: Double
        // A limiter that keeps working means this master has no room for the enhancement. While the device volume
        // leaves room above (the listener can turn up), make it by playing a little quieter and keep the whole
        // enhancement; "Hold: original" is level-matched, so the comparison stays fair. Near full volume, fade the
        // enhancement toward the original instead, and only then give up loudness. Give both back slowly once the
        // limiter has rested for a while.
        headroomDb = min(max(headroomDb, headroomBase), max(headroomCap, 0))
        restTicks = limiterRecent > -0.3 ? restTicks + 1 : 0
        func toward(_ t: Double) -> Double { min(max((t - measuredDiff) * 0.15, -0.3), 0.3) }
        // Act once per tick that actually limited (the 2 s window only gates the way back): one stray peak must
        // not count twenty times.
        if limiterDb < -7, trimDb > 3 {
            // A raise this large under a limiter this deep is not a call for room: the raise itself is wrong (left
            // over from a moment when the output said nothing). Half of the excess goes at once; at 0.15 dB a tick a
            // loud master was crushed for 8 s. Ordinary playback touches -7 dB too, but never with the trim raised.
            step = max(-0.15 + (limiterDb + 7) * 0.5, -3)
        } else if limiterDb < -1.5 {
            if headroomDb < headroomCap - 0.01 {
                headroomDb = min(headroomCap, headroomDb + 0.15)
                step = -0.15
            } else if boostScale > 0 {
                boostScale = max(0, boostScale - 0.04); scaleChanged = true; step = 0
            } else {
                step = trimDb > -1.5 - headroomCap ? -0.1 : 0
            }
        } else if limiterRecent < -0.5 {
            step = min(0, toward(target - headroomDb))
        } else {
            if boostScale < 1 { boostScale = min(1, boostScale + 0.005); scaleChanged = true }
            else if headroomDb > headroomBase, restTicks > 100 { headroomDb = max(headroomBase, headroomDb - 0.01) }
            step = toward(target - headroomDb)
        }
        if raiseHold > 0 { raiseHold -= 1; step = min(step, 0) }
        let new = min(max(trimDb + step, -12), 12)
        guard abs(new - trimDb) > 0.02 else { return scaleChanged }
        trimDb = new
        return true
    }
}
