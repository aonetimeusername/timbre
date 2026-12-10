import Foundation

/// Every tuning layer (device, mode, sliders, room, hearing, adaptive, loudness) is a gain curve in dB on one
/// fixed 1/12-octave grid, 20 Hz – 20 kHz. Layers simply add up; the sum is then fitted to real filters.
enum Grid {
    static let freqs: [Double] = {
        var f: [Double] = []
        var x = 20.0
        while x <= 20000.0 * 1.0001 { f.append(x); x *= pow(2.0, 1.0 / 12.0) }
        return f
    }()
    static var count: Int { freqs.count }
    static let log2s: [Double] = freqs.map { log2($0) }
}

struct Curve: Codable, Equatable {
    var db: [Double]

    init(db: [Double]) {
        precondition(db.count == Grid.count)
        self.db = db
    }

    static var flat: Curve { Curve(db: [Double](repeating: 0, count: Grid.count)) }

    /// Piecewise-linear in log frequency through (Hz, dB) points; flat beyond the ends.
    static func points(_ pts: [(Double, Double)]) -> Curve {
        guard !pts.isEmpty else { return .flat }
        let sorted = pts.sorted { $0.0 < $1.0 }
        var out = [Double](repeating: 0, count: Grid.count)
        for (i, f) in Grid.freqs.enumerated() {
            if f <= sorted.first!.0 { out[i] = sorted.first!.1; continue }
            if f >= sorted.last!.0 { out[i] = sorted.last!.1; continue }
            for k in 1..<sorted.count where f <= sorted[k].0 {
                let (f0, d0) = sorted[k - 1], (f1, d1) = sorted[k]
                let t = (log2(f) - log2(f0)) / max(log2(f1) - log2(f0), 1e-9)
                out[i] = d0 + (d1 - d0) * t
                break
            }
        }
        return Curve(db: out)
    }

    /// Smooth bump: Gaussian in log2 f, `octaves` is the full width at half gain.
    static func bell(_ f0: Double, octaves: Double, _ gain: Double) -> Curve {
        guard gain != 0 else { return .flat }
        let c = log2(f0), sigma = max(octaves, 0.05) / 2.355
        return Curve(db: Grid.log2s.map { gain * exp(-0.5 * pow(($0 - c) / sigma, 2)) })
    }

    /// Smooth shelf below `f` (logistic over ~`octaves`).
    static func lowShelf(_ f: Double, _ gain: Double, octaves: Double = 1.2) -> Curve {
        guard gain != 0 else { return .flat }
        let c = log2(f), s = max(octaves, 0.1) / 4.4
        return Curve(db: Grid.log2s.map { gain / (1 + exp(($0 - c) / s)) })
    }

    static func highShelf(_ f: Double, _ gain: Double, octaves: Double = 1.2) -> Curve {
        guard gain != 0 else { return .flat }
        let c = log2(f), s = max(octaves, 0.1) / 4.4
        return Curve(db: Grid.log2s.map { gain / (1 + exp(-($0 - c) / s)) })
    }

    /// Straight line in dB per octave through 0 dB at `pivot`.
    static func tilt(_ dbPerOctave: Double, pivot: Double = 1000) -> Curve {
        let p = log2(pivot)
        return Curve(db: Grid.log2s.map { ($0 - p) * dbPerOctave })
    }

    static func + (a: Curve, b: Curve) -> Curve { Curve(db: zip(a.db, b.db).map { $0 + $1 }) }
    static func - (a: Curve, b: Curve) -> Curve { Curve(db: zip(a.db, b.db).map { $0 - $1 }) }
    static func * (a: Curve, k: Double) -> Curve { Curve(db: a.db.map { $0 * k }) }
    static func += (a: inout Curve, b: Curve) { a = a + b }

    func value(at f: Double) -> Double {
        let x = log2(max(f, 1))
        if x <= Grid.log2s.first! { return db.first! }
        if x >= Grid.log2s.last! { return db.last! }
        let pos = (x - Grid.log2s[0]) * 12.0
        let i = min(Int(pos), Grid.count - 2)
        let t = pos - Double(i)
        return db[i] + (db[i + 1] - db[i]) * t
    }

    func clamped(_ lo: Double, _ hi: Double) -> Curve { Curve(db: db.map { min(max($0, lo), hi) }) }

    /// Moving average over +-`halfWidth` grid points (1/12 octave each).
    func smoothed(_ halfWidth: Int) -> Curve {
        guard halfWidth > 0 else { return self }
        var out = db
        for i in 0..<db.count {
            let lo = max(0, i - halfWidth), hi = min(db.count - 1, i + halfWidth)
            out[i] = db[lo...hi].reduce(0, +) / Double(hi - lo + 1)
        }
        return Curve(db: out)
    }

    /// Highest boost inside the audible band that matters for headroom.
    var maxBoost: Double {
        var m = 0.0
        for (i, f) in Grid.freqs.enumerated() where f >= 30 && f <= 16000 { m = max(m, db[i]) }
        return m
    }

    /// Same curve, but nothing below `f` is boosted (small speakers cannot play it; their own limiter would pump).
    func noBoostBelow(_ f: Double) -> Curve {
        Curve(db: zip(db, Grid.freqs).map { $1 < f ? min($0, 0) : $0 })
    }

    /// Caps boosts below `f` at `maxDb` (cuts untouched).
    func capBoost(_ maxDb: Double, below f: Double) -> Curve {
        Curve(db: zip(db, Grid.freqs).map { $1 < f ? min($0, maxDb) : $0 })
    }

    /// Caps boosts above `f` at `maxDb` (cuts untouched).
    func capBoost(_ maxDb: Double, above f: Double) -> Curve {
        Curve(db: zip(db, Grid.freqs).map { $1 > f ? min($0, maxDb) : $0 })
    }
}

/// A single parametric bell (room-correction notches etc.).
struct Bell: Codable, Equatable {
    var hz: Double
    var q: Double
    var db: Double
}

/// The graphic part of the EQ: 31 bells on ISO 1/3-octave centres, fitted by least squares to any curve.
enum EQBank {
    static let centers: [Double] = [20, 25, 31.5, 40, 50, 63, 80, 100, 125, 160, 200, 250, 315, 400, 500, 630, 800,
                                    1000, 1250, 1600, 2000, 2500, 3150, 4000, 5000, 6300, 8000, 10000, 12500, 16000, 20000]
    static let q = 2.2

    private static var cache: [Double: (a: [[Double]], solve: [[Double]])] = [:]
    private static let lock = NSLock()

    /// Response of the whole bank on the grid.
    static func response(gains: [Double], sampleRate fs: Double) -> Curve {
        var out = [Double](repeating: 0, count: Grid.count)
        for (j, g) in gains.enumerated() where abs(g) > 1e-6 {
            for (i, f) in Grid.freqs.enumerated() { out[i] += tb_bell_db(fs, centers[j], q, g, f) }
        }
        return Curve(db: out)
    }

    static func response(bells: [Bell], sampleRate fs: Double) -> Curve {
        var out = [Double](repeating: 0, count: Grid.count)
        for b in bells where abs(b.db) > 1e-6 {
            for (i, f) in Grid.freqs.enumerated() { out[i] += tb_bell_db(fs, b.hz, b.q, b.db, f) }
        }
        return Curve(db: out)
    }

    private static func weights() -> [Double] {
        Grid.freqs.map { f in f < 25 ? 0.3 : (f > 18000 ? 0.3 : 1.0) }
    }

    /// (A, (A^T W A + lambda I)^-1 A^T W) for the per-dB bell shapes at this sample rate.
    private static func matrices(_ fs: Double) -> (a: [[Double]], solve: [[Double]]) {
        lock.lock(); defer { lock.unlock() }
        if let m = cache[fs] { return m }
        let n = centers.count, m = Grid.count
        var a = [[Double]](repeating: [Double](repeating: 0, count: n), count: m)
        for i in 0..<m { for j in 0..<n { a[i][j] = tb_bell_db(fs, centers[j], q, 1.0, Grid.freqs[i]) } }
        let w = weights()
        var ata = [[Double]](repeating: [Double](repeating: 0, count: n), count: n)
        for r in 0..<n {
            for c in 0..<n {
                var s = 0.0
                for i in 0..<m { s += a[i][r] * w[i] * a[i][c] }
                ata[r][c] = s + (r == c ? 0.02 : 0)
            }
        }
        let inv = invert(ata)
        var solve = [[Double]](repeating: [Double](repeating: 0, count: m), count: n)
        for r in 0..<n {
            for i in 0..<m {
                var s = 0.0
                for c in 0..<n { s += inv[r][c] * a[i][c] }
                solve[r][i] = s * w[i]
            }
        }
        let result = (a, solve)
        cache[fs] = result
        return result
    }

    /// Band gains (dB) whose cascade follows `target`. Three refinement passes absorb the bells' non-linearity.
    static func fit(_ target: Curve, sampleRate fs: Double) -> [Double] {
        let (_, solve) = matrices(fs)
        var g = [Double](repeating: 0, count: centers.count)
        for _ in 0..<4 {
            let resp = response(gains: g, sampleRate: fs)
            let err = zip(target.db, resp.db).map { $0 - $1 }
            for j in 0..<g.count {
                var d = 0.0
                for i in 0..<err.count { d += solve[j][i] * err[i] }
                g[j] = min(max(g[j] + d, -18), 15)
            }
        }
        return g
    }

    private static func invert(_ m: [[Double]]) -> [[Double]] {
        let n = m.count
        var a = m
        var inv = (0..<n).map { r in (0..<n).map { $0 == r ? 1.0 : 0.0 } }
        for col in 0..<n {
            var pivot = col
            for r in col..<n where abs(a[r][col]) > abs(a[pivot][col]) { pivot = r }
            a.swapAt(col, pivot)
            inv.swapAt(col, pivot)
            let p = a[col][col]
            guard abs(p) > 1e-12 else { continue }
            for c in 0..<n { a[col][c] /= p; inv[col][c] /= p }
            for r in 0..<n where r != col {
                let f = a[r][col]
                if f == 0 { continue }
                for c in 0..<n { a[r][c] -= f * a[col][c]; inv[r][c] -= f * inv[col][c] }
            }
        }
        return inv
    }
}
