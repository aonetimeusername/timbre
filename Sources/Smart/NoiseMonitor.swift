import Foundation

/// Ambient noise estimate. The microphone hears the room *and* our own speakers, so the noise is the part of the
/// mic power that the output does not explain: mic = a · output + noise, fitted over the last ~15 s.
/// Pure maths, fed with one frame every 0.25 s; testable without hardware.
struct NoiseEstimator {
    private(set) var frames: [(x: Double, y: Double)] = []
    let maxFrames = 60
    private(set) var noiseDb: Double?           // dBFS at the microphone, nil until enough data

    mutating func add(output x: Double, mic y: Double) {
        guard x.isFinite, y.isFinite, y >= 0, x >= 0 else { return }
        frames.append((x, y))
        if frames.count > maxFrames { frames.removeFirst(frames.count - maxFrames) }
        guard frames.count >= 12 else { return }
        let n = Double(frames.count)
        let mx = frames.map(\.x).reduce(0, +) / n, my = frames.map(\.y).reduce(0, +) / n
        var sxx = 0.0, sxy = 0.0
        for f in frames { sxx += (f.x - mx) * (f.x - mx); sxy += (f.x - mx) * (f.y - my) }
        var noise: Double
        if mx < 1e-9 {
            noise = my                                        // nothing playing: the mic hears only the room
        } else if sxx > 1e-6 * max(mx * mx, 1e-18) * n {
            let a = max(sxy / sxx, 0)
            noise = my - a * mx
        } else {
            guard let old = noiseDb else { return }          // steady output: can't separate, keep the last value
            noise = pow(10, old / 10)
        }
        // never below the quietest frame's leftover, never above the quietest frame itself
        let minY = frames.map(\.y).min() ?? noise
        noise = min(max(noise, minY * 0.25), minY)
        noiseDb = 10 * log10(max(noise, 1e-12))
    }

    /// 0 in a quiet room (about -62 dBFS at a MacBook microphone), 1 in a loud café or street (-40 dBFS).
    static func factor(noiseDb: Double?) -> Double {
        guard let d = noiseDb else { return 0 }
        return min(max((d + 62) / 22, 0), 1)
    }
}

/// Built-in microphone + estimator. Opt-in (the orange microphone dot stays on while it runs).
final class NoiseMonitor {
    private let mic = MicCapture()
    private var lock = os_unfair_lock()
    private var micSum = 0.0, micCount = 0
    private var hp = 0.0, hpPrev = 0.0
    private var outSum = 0.0, outCount = 0
    private var estimator = NoiseEstimator()
    private(set) var running = false
    private(set) var factor = 0.0
    var paused = false                     // e.g. while a calibration sweep plays

    func start() throws {
        guard !running else { return }
        mic.onChunk = { [weak self] p, n in self?.feedMic(p, n) }
        try mic.start()
        running = true
    }

    func stop() {
        mic.stop()
        running = false
        estimator = NoiseEstimator()
        factor = 0
    }

    private func feedMic(_ p: UnsafePointer<Float>, _ n: Int) {
        // one-pole high-pass ~150 Hz: desk rumble and handling noise are not what masks music
        let k = exp(-2 * Double.pi * 150 / max(mic.sampleRate, 8000))
        var s = 0.0
        for i in 0..<n {
            let x = Double(p[i])
            hp = k * (hp + x - hpPrev)
            hpPrev = x
            s += hp * hp
        }
        os_unfair_lock_lock(&lock)
        micSum += s; micCount += n
        os_unfair_lock_unlock(&lock)
    }

    /// Output power from the analyzer (main thread, ~30 Hz).
    func output(meanSquare: Double, volumeDb: Double?) {
        guard running else { return }
        let g = pow(10, (volumeDb ?? 0) / 10)
        outSum += meanSquare * g; outCount += 1
    }

    /// Every 0.25 s from the app timer. Returns the new 0...1 factor.
    @discardableResult
    func tick() -> Double {
        guard running else { return 0 }
        os_unfair_lock_lock(&lock)
        let m = micCount > 0 ? micSum / Double(micCount) : -1
        micSum = 0; micCount = 0
        os_unfair_lock_unlock(&lock)
        let o = outCount > 0 ? outSum / Double(outCount) : 0
        outSum = 0; outCount = 0
        guard m >= 0, !paused else { return factor }
        estimator.add(output: o, mic: m)
        let target = NoiseEstimator.factor(noiseDb: estimator.noiseDb)
        factor += (target - factor) * 0.1                    // ~2.5 s to settle, no jumps
        return factor
    }

    var noiseDb: Double? { estimator.noiseDb }
}
