import Foundation

/// Békésy tracking for one tone: while the button is held ("I hear it") the level falls, when released it rises.
/// The threshold is the average of the turning points. Pure maths: driven by `step`, testable with a simulated ear.
struct BekesyTracker {
    let startDb: Double
    let floorDb: Double
    let ceilingDb: Double
    private(set) var level: Double
    private(set) var reversals: [Double] = []
    private(set) var elapsed = 0.0
    private var lastPressed: Bool?
    private var atCeiling = 0.0
    private(set) var finished = false
    private(set) var threshold: Double?

    static let reversalsNeeded = 8
    static let maxSeconds = 45.0

    init(startDb: Double = -45, floorDb: Double = -120, ceilingDb: Double = -15) {
        self.startDb = startDb
        self.floorDb = floorDb
        self.ceilingDb = ceilingDb
        level = startDb
    }

    /// Fast until the first two turning points, then slow and precise.
    var rateDbPerSecond: Double { reversals.count < 2 ? 6 : 2.5 }

    mutating func step(pressed: Bool, dt: Double) {
        guard !finished else { return }
        elapsed += dt
        if let last = lastPressed, last != pressed { reversals.append(level) }
        lastPressed = pressed
        level += (pressed ? -1 : 1) * rateDbPerSecond * dt
        level = min(max(level, floorDb), ceilingDb)
        atCeiling = (!pressed && level >= ceilingDb) ? atCeiling + dt : 0
        if reversals.count >= Self.reversalsNeeded {
            finish()
        } else if atCeiling > 5 {
            threshold = ceilingDb                       // not heard even at the loudest test level
            finished = true
        } else if elapsed > Self.maxSeconds {
            finish()
        }
    }

    private mutating func finish() {
        finished = true
        let usable = Array(reversals.dropFirst(2))     // the fast part only finds the neighbourhood
        if usable.count >= 4 {
            threshold = usable.reduce(0, +) / Double(usable.count)
        } else if let lastFew = reversals.suffix(4).nonEmpty {
            threshold = lastFew.reduce(0, +) / Double(lastFew.count)
        } else {
            threshold = nil
        }
    }

    /// Turning points that disagree by more than this make the result unreliable (guessing, noise).
    var spread: Double {
        let usable = Array(reversals.dropFirst(2))
        guard let lo = usable.min(), let hi = usable.max() else { return 99 }
        return hi - lo
    }
}

private extension ArraySlice {
    var nonEmpty: ArraySlice? { isEmpty ? nil : self }
}

/// The whole test: frequencies × ears, in a fixed order that starts with the easiest tone.
struct HearingPlan {
    static let freqs: [Double] = [1000, 2000, 4000, 8000, 500, 250, 3000, 6000]
    struct Step: Equatable { let ear: Int; let freq: Double }   // ear 0 = left, 1 = right
    static var steps: [Step] {
        [0, 1].flatMap { ear in freqs.map { Step(ear: ear, freq: $0) } }
    }

    static func profile(thresholds: [Step: Double], deviceName: String, date: Date = Date()) -> HearingProfile? {
        let fs = freqs.sorted()
        var l: [Double] = [], r: [Double] = []
        for f in fs {
            guard let a = thresholds[Step(ear: 0, freq: f)], let b = thresholds[Step(ear: 1, freq: f)] else { return nil }
            l.append(a); r.append(b)
        }
        return HearingProfile(date: date, freqs: fs, left: l, right: r, deviceName: deviceName)
    }
}

extension HearingPlan.Step: Hashable {}
