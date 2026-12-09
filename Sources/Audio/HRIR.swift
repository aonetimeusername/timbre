import Foundation

/// Head-related impulse responses taken from macOS's generic HRTF (AVAudioEnvironmentNode, offline): an impulse on
/// a point source at an azimuth, what reaches each ear. The scene's tables are measured this way on the user's own Mac
/// when Timbre starts (`installScene`, about 0.3 s) and handed to the DSP; the live path never calls the renderer.
enum HRIR {
    struct Pair { var left: [Float]; var right: [Float]; var onset: Int; var tailEnergy: Double }

    /// `azimuth` in degrees, negative to the left, 0 straight ahead, ±180 behind. `taps` samples from just before the
    /// earlier ear's onset; `tailEnergy` is the share of energy cut off after them.
    static func measure(azimuth: Double, rate: Double, taps: Int = 256, algorithm: Binaural.Algorithm = .hrtfhq) throws -> Pair {
        let n = Int(rate / 4), at = 2048
        var x = [Float](repeating: 0, count: 2 * n)
        x[2 * at] = 1                       // left player only
        // renderRaw puts the left player at -angle: ask for the mirrored angle so the impulse comes from `azimuth`
        let y = try Binaural.renderRaw(x, rate: rate, angle: -azimuth, room: 0, algorithm: algorithm)
        var peak: Float = 0
        for v in y { peak = max(peak, abs(v)) }
        var onset = 0
        for i in 0..<n where abs(y[2 * i]) > 0.02 * peak || abs(y[2 * i + 1]) > 0.02 * peak { onset = i; break }
        let from = max(0, onset - 8)
        var l = [Float](repeating: 0, count: taps), r = l
        var kept = 0.0, total = 0.0
        for i in from..<n {
            let a = Double(y[2 * i]), b = Double(y[2 * i + 1])
            total += a * a + b * b
            if i - from < taps { l[i - from] = y[2 * i]; r[i - from] = y[2 * i + 1]; kept += a * a + b * b }
        }
        // a short fade at the end so the cut adds no click
        let fade = min(32, taps / 4)
        for k in 0..<fade {
            let g = Float(0.5 * (1 + cos(Double.pi * Double(k + 1) / Double(fade + 1))))
            l[taps - fade + k] *= g; r[taps - fade + k] *= g
        }
        return Pair(left: l, right: r, onset: onset - at, tailEnergy: total > 0 ? 1 - kept / total : 0)
    }

    static func describe(_ p: Pair, rate: Double) -> String {
        func e(_ a: [Float]) -> Double { 10 * log10(max(a.reduce(0) { $0 + Double($1) * Double($1) }, 1e-20)) }
        func first(_ a: [Float]) -> Int { let m = a.map { abs($0) }.max() ?? 0; return a.firstIndex { abs($0) > 0.1 * m } ?? 0 }
        return String(format: "onset %d (latency), ILD L-R %+.1f dB, ITD R-L %+.2f ms, energy L %.1f R %.1f dB, cut tail %.2f%%",
                      p.onset, e(p.left) - e(p.right), Double(first(p.right) - first(p.left)) / rate * 1000, e(p.left), e(p.right), p.tailEnergy * 100)
    }
}

extension HRIR {
    static let tableAzimuths: [Double] = [0, 30, 60, 90, 110, 135, 160, 180]
    static let sceneAzimuths: [Double] = [60, 110, 160]         // the directions the DSP's reflections come from
    static let tableTaps = 128                                   // = TB_SCENE_TAPS

    /// Near- and far-ear responses for a source on the left at `azimuth`, left/right averaged with the mirrored source
    /// so the image cannot lean. Values rounded to 7 decimals, as the tables were when they were compiled in, so the
    /// sound stays bit for bit what it was.
    static func pair(azimuth az: Double, rate: Double) throws -> (near: [Float], far: [Float]) {
        let a = try measure(azimuth: -az, rate: rate, taps: tableTaps)       // source on the left
        let b = try measure(azimuth: az, rate: rate, taps: tableTaps)        // its mirror on the right
        func round7(_ v: Float) -> Float { Float(String(format: "%.7f", v)) ?? v }
        return (zip(a.left, b.right).map { round7(0.5 * ($0 + $1)) }, zip(a.right, b.left).map { round7(0.5 * ($0 + $1)) })
    }

    /// Measures the scene's responses at 44.1 and 48 kHz once per process and hands them to the DSP. Call before
    /// creating an engine; later calls return at once. False if the renderer failed (the scene then stays off).
    @discardableResult
    static func installScene() -> Bool { sceneInstalled }

    private static let sceneInstalled: Bool = {
        let started = Date()
        var ok = true
        for rate in [44100.0, 48000.0] {
            do {
                var table: [Float] = []
                for az in sceneAzimuths {
                    let p = try pair(azimuth: az, rate: rate)
                    table += p.near + p.far
                }
                tb_scene_set_hrir(rate, table)
            } catch {
                ok = false
                Log.write("scene: could not measure head responses at \(Int(rate)) Hz (\(error)); the scene stays off")
            }
        }
        if ok { Log.write(String(format: "scene: head responses measured in %.2f s", Date().timeIntervalSince(started))) }
        return ok
    }()

    /// Developer check: writes all eight directions as a C header, to compare a macOS update's renderer with an
    /// earlier one (`Timbre --hrir-table out.h`, then diff).
    static func writeTable(to path: String) throws {
        var out = """
        // Written by `Timbre --hrir-table` from macOS's generic HRTF (AVAudioEnvironmentNode, HRTFHQ), for comparison only.
        // tb_hrir_<rate>[direction][0 = near ear, 1 = far ear][tap], a source on the listener's left at tb_hrir_az
        // degrees (0 ahead, 90 left, 180 behind). Same time origin for all, a few samples before the near ear's onset.
        #pragma once
        #define TB_HRIR_TAPS \(tableTaps)
        #define TB_HRIR_DIRS \(tableAzimuths.count)
        static const float tb_hrir_az[TB_HRIR_DIRS] = {\(tableAzimuths.map { String(format: "%.0f", $0) }.joined(separator: ", "))};

        """
        for rate in [44100.0, 48000.0] {
            out += "static const float tb_hrir_\(Int(rate / 1000))k[TB_HRIR_DIRS][2][TB_HRIR_TAPS] = {\n"
            for az in tableAzimuths {
                let p = try pair(azimuth: az, rate: rate)
                func row(_ v: [Float]) -> String { v.map { String(format: "%.7ff", $0) }.joined(separator: ",") }
                out += "  { // \(Int(az))°\n    {\(row(p.near))},\n    {\(row(p.far))} },\n"
            }
            out += "};\n"
        }
        try out.write(toFile: path, atomically: true, encoding: .utf8)
    }
}
