import AppKit
import SwiftUI

/// Pictures for the README and the disk image, rendered like the other snapshots (`Timbre --snapshot dir hero`).
/// Every colour is fixed, so the light and dark renders come out the same.
enum Promo {
    static let coral = Color(red: 0.93, green: 0.33, blue: 0.42)
    static let iconGradient = LinearGradient(colors: [Color(red: 0.98, green: 0.45, blue: 0.32), Color(red: 0.86, green: 0.22, blue: 0.50)],
                                             startPoint: .leading, endPoint: .trailing)

    /// The real app icon from the bundle (not the simplified glyph); the glyph when run outside the bundle.
    static var icon: NSImage? {
        Bundle.main.url(forResource: "AppIcon", withExtension: "icns").flatMap(NSImage.init(contentsOf:))
    }

    /// The ripple the demo spectrum uses, so the floor and the panel agree.
    static func ripple(_ i: Int, _ a: Double, _ b: Double) -> Double { a * sin(1.3 * Double(i)) + b * cos(0.47 * Double(i)) }
}

/// README hero: 1280 × 680 pt. Name, promise and three outputs on the left, the live panel on the right, the
/// spectrum and the curve along the bottom.
struct HeroView: View {
    let model: AppModel

    var body: some View {
        ZStack(alignment: .topLeading) {
            LinearGradient(colors: [Color(red: 0.09, green: 0.06, blue: 0.10), Color(red: 0.21, green: 0.07, blue: 0.14)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            RadialGradient(colors: [Promo.coral.opacity(0.32), .clear], center: UnitPoint(x: 0.78, y: 0.50), startRadius: 10, endRadius: 460)
            RadialGradient(colors: [Color(red: 0.98, green: 0.45, blue: 0.32).opacity(0.10), .clear],
                           center: UnitPoint(x: 0.06, y: 0.08), startRadius: 0, endRadius: 380)
            floor
            curve
            words
                .frame(width: 560, alignment: .leading)
                .position(x: 72 + 280, y: 320)
            panel
                .position(x: 1208 - 212.5, y: 60 + 280)
        }
        .frame(width: 1280, height: 680)
        .clipped()
    }

    private var floor: some View {
        Canvas { ctx, size in
            let n = 48, step = size.width / CGFloat(n)
            for i in 0..<n {
                let h = min(max(96 - 56 * Double(i) / 47 + Promo.ripple(i, 10, 7), 22), 104)
                let rect = CGRect(x: step * (CGFloat(i) + 0.5) - 7, y: size.height - CGFloat(h), width: 14, height: CGFloat(h) + 8)
                ctx.fill(Path(roundedRect: rect, cornerRadius: 7),
                         with: .linearGradient(Gradient(colors: [Promo.coral.opacity(0.55), Promo.coral.opacity(0.10)]),
                                               startPoint: CGPoint(x: 0, y: rect.minY), endPoint: CGPoint(x: 0, y: size.height)))
            }
        }
    }

    private var curve: some View {
        Canvas { ctx, size in
            guard let t = model.tuning else { return }
            let c = (t.curveL + t.curveR) * 0.5
            let lo = log(35.0), hi = log(16000.0)
            var p = Path()
            for k in 0...160 {
                let f = exp(lo + (hi - lo) * Double(k) / 160)
                let pt = CGPoint(x: size.width * CGFloat(k) / 160, y: 590 - 6 * CGFloat(c.value(at: f)))
                if k == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
            }
            ctx.stroke(p, with: .color(.white.opacity(0.30)), style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
        }
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                if let icon = Promo.icon {
                    Image(nsImage: icon).resizable().interpolation(.high).frame(width: 112, height: 112).padding(.leading, -11)
                } else {
                    AppGlyph(size: 96)
                }
                Text("Timbre").font(.system(size: 88, weight: .heavy)).foregroundStyle(.white)
            }
            Text(tr("Tuned for what you're listening on.", "Звук под то,\nна чём слушаете."))
                .font(.system(size: 40, weight: .bold)).foregroundStyle(.white)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 20)
            Text(tr("Timbre sits in the menu bar and processes everything your Mac plays, with a separate sound for its own speakers, for headphones and for external speakers.",
                    "Timbre живёт в строке меню и обрабатывает всё, что играет мак. Для его динамиков, для наушников и для колонок звук настраивается отдельно."))
                .font(.system(size: 21)).foregroundStyle(.white.opacity(0.72))
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: 540, alignment: .leading)
                .padding(.top, 16)
            HStack(spacing: 10) {
                chip(tr("Mac speakers", "Динамики Mac"), DeviceKind.laptop.symbol)
                chip(tr("Headphones", "Наушники"), DeviceKind.headphones.symbol)
                chip(tr("Speakers & TV", "Колонки и ТВ"), DeviceKind.external.symbol)
            }
            .padding(.top, 22)
            Text(tr("Free · Open source · macOS 14.2 or later", "Бесплатно · Открытый код · macOS 14.2 и новее"))
                .font(.system(size: 15, weight: .medium)).foregroundStyle(.white.opacity(0.55))
                .padding(.top, 14)
        }
    }

    private func chip(_ title: String, _ symbol: String) -> some View {
        HStack(spacing: 7) {
            Image(systemName: symbol).font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color(red: 1.0, green: 0.55, blue: 0.52))
            Text(title).font(.system(size: 16, weight: .semibold)).foregroundStyle(.white.opacity(0.9))
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(Capsule().fill(.white.opacity(0.10)))
    }

    private var panel: some View {
        PanelView(model: model)
            .frame(width: 340)
            .background(Color(red: 0.12, green: 0.11, blue: 0.13))
            .environment(\.colorScheme, .dark)
            .clipShape(RoundedRectangle(cornerRadius: 14.4, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14.4, style: .continuous).strokeBorder(.white.opacity(0.12), lineWidth: 0.8))
            .scaleEffect(1.25)
            .frame(width: 425, height: 560)
            .shadow(color: .black.opacity(0.55), radius: 40, y: 18)
    }
}

/// Disk image window: 600 × 400 pt. A light sheet over a raspberry floor whose edge is a row of spectrum bars; the
/// icons (Timbre at 150, Applications at 450, y 190) stand on the edge and Finder's labels fall on the floor, where
/// both black and white label text read.
struct DMGBackgroundView: View {
    static let floorTop: CGFloat = 240
    static let floor = Color(red: 0.82, green: 0.24, blue: 0.46)

    var body: some View {
        ZStack(alignment: .topLeading) {
            LinearGradient(colors: [Color(red: 0.995, green: 0.965, blue: 0.945), Color(red: 0.985, green: 0.925, blue: 0.905)],
                           startPoint: .top, endPoint: .bottom)
                .frame(height: Self.floorTop)
            Canvas { ctx, size in
                ctx.fill(Path(CGRect(x: 0, y: Self.floorTop, width: size.width, height: size.height - Self.floorTop)), with: .color(Self.floor))
                for i in 0..<40 {
                    let h = CGFloat(10 + Promo.ripple(i, 5, 3))
                    let r = CGRect(x: 15 * (CGFloat(i) + 0.5) - 4.5, y: Self.floorTop - h, width: 9, height: h + 6)
                    ctx.fill(Path(roundedRect: r, cornerRadius: 4.5), with: .color(Self.floor))
                }
            }
            arrow.position(x: 300, y: 190)
            VStack(spacing: 4) {
                Text("Drag Timbre to Applications").font(.system(size: 15, weight: .semibold))
                Text("Перетащите Timbre в «Программы»").font(.system(size: 13, weight: .medium))
            }
            .foregroundStyle(.white)
            .position(x: 300, y: 329)
        }
        .frame(width: 600, height: 400)
    }

    /// Six rounded bars and a chevron, in the icon's gradient.
    private var arrow: some View {
        HStack(spacing: 7) {
            ForEach(Array([14, 26, 16, 34, 20, 12].enumerated()), id: \.offset) { _, h in
                Capsule().frame(width: 8, height: CGFloat(h))
            }
            Image(systemName: "chevron.right").font(.system(size: 40, weight: .heavy)).padding(.leading, 6)
        }
        .foregroundStyle(Promo.iconGradient)
    }
}
