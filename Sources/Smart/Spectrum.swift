import Accelerate
import Foundation

/// Windowed FFT power spectrum (vDSP). Used by the live visualizer and the offline render report.
final class SpectrumAnalyzer {
    let size: Int
    private let log2n: vDSP_Length
    private let setup: FFTSetup
    private var window: [Float]
    private var real: [Float]
    private var imag: [Float]
    private var buffer: [Float]

    init(size: Int = 4096) {
        self.size = size
        log2n = vDSP_Length(log2(Double(size)))
        setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!
        window = [Float](repeating: 0, count: size)
        vDSP_hann_window(&window, vDSP_Length(size), Int32(vDSP_HANN_NORM))
        real = [Float](repeating: 0, count: size / 2)
        imag = real
        buffer = [Float](repeating: 0, count: size)
    }

    deinit { vDSP_destroy_fftsetup(setup) }

    /// Power per bin (size/2 bins) of `size` mono samples.
    func power(_ x: UnsafePointer<Float>) -> [Float] {
        vDSP_vmul(x, 1, window, 1, &buffer, 1, vDSP_Length(size))
        var out = [Float](repeating: 0, count: size / 2)
        real.withUnsafeMutableBufferPointer { rp in
            imag.withUnsafeMutableBufferPointer { ip in
                var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                buffer.withUnsafeBufferPointer { bp in
                    bp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: size / 2) {
                        vDSP_ctoz($0, 2, &split, 1, vDSP_Length(size / 2))
                    }
                }
                vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                vDSP_zvmags(&split, 1, &out, 1, vDSP_Length(size / 2))
            }
        }
        var scale = 1 / Float(size * size)
        vDSP_vsmul(out, 1, &scale, &out, 1, vDSP_Length(size / 2))
        return out
    }

    /// Sums bin power into fractional-octave bands around `centers`; returns dB.
    static func bands(_ power: [Float], sampleRate fs: Double, centers: [Double], fraction: Double = 1.0 / 3.0) -> [Double] {
        let binHz = fs / Double(power.count * 2)
        let half = pow(2.0, fraction / 2)
        return centers.map { c in
            let lo = max(1, Int((c / half) / binHz)), hi = min(power.count - 1, Int((c * half) / binHz))
            var s: Float = 0
            if hi >= lo { for k in lo...hi { s += power[k] } } else { s = power[min(lo, power.count - 1)] }
            return 10 * log10(Double(max(s, 1e-20)))
        }
    }
}

/// Long-term average spectrum of a whole interleaved stereo signal (offline).
enum LTAS {
    static func of(_ x: [Float], sampleRate: Double, size: Int = 4096) -> [Float] {
        let fft = SpectrumAnalyzer(size: size)
        let frames = x.count / 2
        var mono = [Float](repeating: 0, count: size)
        var acc = [Float](repeating: 0, count: size / 2)
        var count = 0
        var pos = 0
        while pos + size <= frames {
            for i in 0..<size { mono[i] = 0.5 * (x[2 * (pos + i)] + x[2 * (pos + i) + 1]) }
            let p = mono.withUnsafeBufferPointer { fft.power($0.baseAddress!) }
            vDSP_vadd(acc, 1, p, 1, &acc, 1, vDSP_Length(size / 2))
            count += 1
            pos += size / 2
        }
        if count > 0 { var k = 1 / Float(count); vDSP_vsmul(acc, 1, &k, &acc, 1, vDSP_Length(size / 2)) }
        return acc
    }
}
