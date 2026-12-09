import SwiftUI

/// Live spectrum: what comes in (grey outline) and what goes out (colour), with the current correction curve.
struct SpectrumView: View {
    @ObservedObject var meters: MeterModel
    var curve: Curve?
    var active: Bool
    var comparing: Bool

    private static let floorDb: Float = -78, topDb: Float = -12

    var body: some View {
        let snap = meters.snapshot
        Canvas { ctx, size in
            let w = size.width, h = size.height
            let n = max(snap.spectrumOut.count, 1)
            func y(_ db: Float) -> CGFloat {
                let t = (min(max(db, Self.floorDb), Self.topDb) - Self.floorDb) / (Self.topDb - Self.floorDb)
                return h - CGFloat(t) * (h - 6)
            }
            // grid: 100 Hz, 1 kHz, 10 kHz
            for f in [100.0, 1000.0, 10000.0] {
                let x = Self.x(f, w)
                var p = Path(); p.move(to: CGPoint(x: x, y: 0)); p.addLine(to: CGPoint(x: x, y: h))
                ctx.stroke(p, with: .color(.secondary.opacity(0.15)), lineWidth: 0.5)
            }
            if !snap.spectrumOut.isEmpty {
                let barW = w / CGFloat(n)
                // before: grey ghost bars; after: coloured bars on top
                for i in 0..<min(n, snap.spectrumIn.count) {
                    let top = y(snap.spectrumIn[i])
                    let r = CGRect(x: CGFloat(i) * barW + 1, y: top, width: max(barW - 2, 1), height: h - top)
                    ctx.fill(Path(roundedRect: r, cornerRadius: 1.5), with: .color(.primary.opacity(0.13)))
                }
                for i in 0..<n {
                    let top = y(snap.spectrumOut[i])
                    let r = CGRect(x: CGFloat(i) * barW + 2, y: top, width: max(barW - 4, 1), height: h - top)
                    ctx.fill(Path(roundedRect: r, cornerRadius: 1.5),
                             with: .linearGradient(Gradient(colors: [Color.brand.opacity(comparing ? 0.25 : 0.9), Color.brand.opacity(comparing ? 0.08 : 0.3)]),
                                                   startPoint: CGPoint(x: 0, y: top), endPoint: CGPoint(x: 0, y: h)))
                }
            }
            // correction curve, 0 dB at 58 % height; the scale follows the curve (±4…12 dB) so gentle work is visible
            if let curve, active {
                let scale = CurveChart.autoRange(curve, floor: 4)
                let mid = h * 0.42
                var base = Path(); base.move(to: CGPoint(x: 0, y: mid)); base.addLine(to: CGPoint(x: w, y: mid))
                ctx.stroke(base, with: .color(.secondary.opacity(0.3)), style: StrokeStyle(lineWidth: 0.5, dash: [3, 3]))
                var p = Path()
                var first = true
                for (i, f) in Grid.freqs.enumerated() where f >= 30 && f <= 18000 {
                    let pt = CGPoint(x: Self.x(f, w), y: mid - CGFloat(curve.db[i] / scale) * h * 0.38)
                    if first { p.move(to: pt); first = false } else { p.addLine(to: pt) }
                }
                ctx.stroke(p, with: .color(.primary.opacity(comparing ? 0.3 : 0.75)), style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
            }
        }
        .overlay(alignment: .topTrailing) {
            if !snap.playing {
                Text(tr("silence", "тишина"))
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .padding(6)
            }
        }
    }

    static func x(_ f: Double, _ w: CGFloat) -> CGFloat {
        let t = (log2(f) - log2(35)) / (log2(16000) - log2(35))
        return CGFloat(t) * w
    }
}

/// Static frequency-response chart for the window: one or two curves on a 20 Hz – 20 kHz, ±range dB grid.
struct CurveChart: View {
    struct Line: Identifiable {
        let id = UUID()
        let curve: Curve
        let color: Color
        var dashed = false
        var label: String
    }
    let lines: [Line]
    var range: Double = 12

    /// A scale that makes the curve fill about two thirds of the chart: a multiple of 3 dB between floor and 12.
    static func autoRange(_ curves: Curve..., floor: Double = 3) -> Double {
        var peak = 0.0
        for c in curves { for (i, f) in Grid.freqs.enumerated() where f >= 30 && f <= 18000 { peak = max(peak, abs(c.db[i])) } }
        return min(max((peak * 1.5 / 3).rounded(.up) * 3, floor), 12)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Canvas { ctx, size in
                let w = size.width, h = size.height
                func x(_ f: Double) -> CGFloat { CGFloat((log2(f) - log2(20)) / (log2(20000) - log2(20))) * w }
                func y(_ db: Double) -> CGFloat { h / 2 - CGFloat(min(max(db, -range), range) / range) * (h / 2 - 4) }
                for f in [50.0, 100, 200, 500, 1000, 2000, 5000, 10000] {
                    var p = Path(); p.move(to: CGPoint(x: x(f), y: 0)); p.addLine(to: CGPoint(x: x(f), y: h))
                    ctx.stroke(p, with: .color(.secondary.opacity(0.15)), lineWidth: 0.5)
                }
                for d in stride(from: -range, through: range, by: range / 2) {
                    var p = Path(); p.move(to: CGPoint(x: 0, y: y(d))); p.addLine(to: CGPoint(x: w, y: y(d)))
                    ctx.stroke(p, with: .color(.secondary.opacity(d == 0 ? 0.4 : 0.15)), lineWidth: d == 0 ? 0.8 : 0.5)
                }
                for line in lines {
                    var p = Path()
                    for (i, f) in Grid.freqs.enumerated() {
                        let pt = CGPoint(x: x(f), y: y(line.curve.db[i]))
                        if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
                    }
                    ctx.stroke(p, with: .color(line.color), style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round, dash: line.dashed ? [4, 3] : []))
                }
                for (f, s) in [(100.0, "100"), (1000.0, "1k"), (10000.0, "10k")] {
                    ctx.draw(Text(s).font(.system(size: 9)).foregroundColor(.secondary), at: CGPoint(x: x(f) + 2, y: h - 6), anchor: .leading)
                }
                ctx.draw(Text("+\(Int(range)) " + tr("dB", "дБ")).font(.system(size: 9)).foregroundColor(.secondary), at: CGPoint(x: 3, y: 8), anchor: .leading)
                ctx.draw(Text("−\(Int(range))").font(.system(size: 9)).foregroundColor(.secondary), at: CGPoint(x: 3, y: h - 8), anchor: .leading)
            }
            .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.4)))
            if lines.count > 1 || lines.first?.label.isEmpty == false {
                HStack(spacing: 14) {
                    ForEach(lines) { l in
                        HStack(spacing: 5) {
                            RoundedRectangle(cornerRadius: 1).fill(l.color).frame(width: 14, height: 3)
                            Text(l.label).font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }
}
