import Foundation

/// "Tuned to the track": compares the long-term balance of what is playing with how well-mastered material of the
/// same kind usually sounds, and suggests a gentle, broad correction (max +-2.5 dB, six wide regions, slow).
/// Thin recordings get a little body, boomy ones get cleaned up, dull ones get a bit of air.
final class TonalBalancer {
    struct Region { let lo: Double; let hi: Double; let center: Double }
    static let regions: [Region] = [
        Region(lo: 25, hi: 60, center: 40), Region(lo: 60, hi: 200, center: 110), Region(lo: 200, hi: 600, center: 350),
        Region(lo: 600, hi: 2000, center: 1100), Region(lo: 2000, hi: 6000, center: 3500), Region(lo: 6000, hi: 16000, center: 10000),
    ]

    /// Average 1/3-octave band levels of commercial pop/rock masters, dB relative to 1 kHz.
    private static let musicBands: [(Double, Double)] = [
        (25, -2), (31.5, 2), (40, 4), (50, 5.5), (63, 6), (80, 6), (100, 5.5), (125, 5), (160, 4.5), (200, 4),
        (250, 3.5), (315, 3), (400, 2.5), (500, 2), (630, 1.5), (800, 0.8), (1000, 0), (1250, -0.8), (1600, -1.6),
        (2000, -2.4), (2500, -3.2), (3150, -4), (4000, -4.8), (5000, -5.6), (6300, -6.5), (8000, -7.8),
        (10000, -9.5), (12500, -12), (16000, -16),
    ]

    enum Style: String { case balanced, bassHeavy, acoustic }

    static func target(_ style: Style) -> [Double] {
        let bands = musicBands.map { f, d -> (Double, Double) in
            switch style {
            case .balanced: return (f, d)
            case .bassHeavy: return (f, d + (f < 100 ? 3 : (f < 200 ? 1.5 : 0)))
            case .acoustic: return (f, d + (f < 80 ? -3 : (f < 200 ? -1.5 : (f > 6000 ? -1 : 0))))
            }
        }
        var power = [Double](repeating: 0, count: regions.count)
        for (f, d) in bands {
            for (i, r) in regions.enumerated() where f >= r.lo && f < r.hi { power[i] += pow(10, d / 10) }
        }
        let total = power.reduce(0, +)
        return power.map { 10 * log10(max($0, 1e-12) / total) }
    }

    private var filters: [[Biquad]]
    private var frameSum: [Double]
    private var frameCount = 0
    private let frameLen: Int
    private var ltas: [Double]
    private var gatedFrames = 0
    private var correction: [Double]
    var style: Style = .balanced
    private(set) var curve: Curve = .flat
    /// Last measured region balance minus target, for the UI ("more bass than usual").
    private(set) var deviation: [Double]

    init(sampleRate fs: Double) {
        frameLen = Int(0.1 * fs)
        filters = Self.regions.map { r in
            var hp = Biquad(), lp = Biquad()
            Self.butter(&hp, fs: fs, f: r.lo, highpass: true)
            Self.butter(&lp, fs: fs, f: r.hi, highpass: false)
            return [hp, lp]
        }
        frameSum = [Double](repeating: 0, count: Self.regions.count)
        ltas = frameSum
        correction = frameSum
        deviation = frameSum
    }

    private static func butter(_ b: inout Biquad, fs: Double, f: Double, highpass: Bool) {
        let w0 = 2 * Double.pi * min(f, fs * 0.45) / fs, alpha = sin(w0) / (2 * 0.7071), c = cos(w0)
        let a0 = 1 + alpha
        if highpass {
            b.b0 = (1 + c) / 2 / a0; b.b1 = -(1 + c) / a0; b.b2 = (1 + c) / 2 / a0
        } else {
            b.b0 = (1 - c) / 2 / a0; b.b1 = (1 - c) / a0; b.b2 = (1 - c) / 2 / a0
        }
        b.a1 = -2 * c / a0
        b.a2 = (1 - alpha) / a0
    }

    /// A new track: forget the old balance (the correction itself glides over).
    func reset() {
        ltas = [Double](repeating: 0, count: Self.regions.count)
        gatedFrames = 0
    }

    func feed(_ x: UnsafePointer<Float>, frames: Int) {
        var total = 0.0
        for i in 0..<frames {
            let m = 0.5 * (Double(x[2 * i]) + Double(x[2 * i + 1]))
            for k in 0..<filters.count {
                let y = filters[k][1].process(filters[k][0].process(m))
                frameSum[k] += y * y
            }
            total += m * m
            frameCount += 1
            if frameCount >= frameLen {
                let rmsDb = 10 * log10(max(frameSum.reduce(0, +) / Double(frameCount), 1e-12))
                if rmsDb > -50 {
                    gatedFrames += 1
                    let k = max(1.0 / Double(gatedFrames), 1.0 / 80.0)     // ~8 s memory once settled
                    for j in 0..<ltas.count { ltas[j] += (frameSum[j] / Double(frameCount) - ltas[j]) * k }
                }
                for j in 0..<frameSum.count { frameSum[j] = 0 }
                frameCount = 0
            }
        }
        _ = total
    }

    /// Recomputes the suggestion; returns true if the curve moved noticeably.
    func update(content: ContentKind, dt: Double) -> Bool {
        var goal = [Double](repeating: 0, count: Self.regions.count)
        let confidence = min(Double(gatedFrames) / 30.0, 1.0)     // 3 s of real signal before full effect
        if content != .speech && content != .unknown && gatedFrames > 5 {
            let total = ltas.reduce(0, +)
            if total > 0 {
                let measured = ltas.map { 10 * log10(max($0, 1e-14) / total) }
                let t = Self.target(style)
                deviation = zip(measured, t).map { $0 - $1 }
                let alpha = (content == .music ? 0.4 : 0.25) * confidence
                goal = deviation.map { -alpha * $0 }
                // only the balance, not the level: centre on the mid regions
                let mid = (goal[2] + goal[3] + goal[4]) / 3
                goal = goal.map { min(max($0 - mid, -2.5), 2.5) }
            }
        }
        var moved = false
        let maxStep = 0.5 * dt     // dB per second
        for i in 0..<correction.count {
            let d = min(max(goal[i] - correction[i], -maxStep), maxStep)
            if abs(d) > 1e-4 { correction[i] += d; moved = true }
        }
        guard moved else { return false }
        let newCurve = Curve.points(zip(Self.regions.map { $0.center }, correction).map { ($0, $1) }).smoothed(6)
        let change = zip(newCurve.db, curve.db).map { abs($0 - $1) }.max() ?? 0
        guard change > 0.05 else { return false }    // keep accumulating against what was last handed out
        curve = newCurve
        return true
    }
}
