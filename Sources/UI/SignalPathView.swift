import SwiftUI

/// The sound's way to the ears, live, one strip per stage: as recorded, after Timbre, and on Bluetooth an
/// estimate of what the link's compression leaves. What the headphones themselves do is not drawn: nothing on
/// the Mac can hear it.
struct SignalPathView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var meters: MeterModel

    var body: some View {
        let snap = meters.snapshot
        let bluetooth = model.device?.isBluetooth ?? false
        VStack(alignment: .leading, spacing: 10) {
            stage("1", tr("As recorded", "В записи"),
                  tr("What the app plays: the digital signal, taken before the sound card.",
                     "То, что играет приложение: цифровой сигнал, взятый до звуковой карты."),
                  Strip(bars: snap.spectrumIn, color: .secondary))
            stage("2", tr("After Timbre", "После Timbre"),
                  bluetooth ? tr("What Timbre hands on, still uncompressed. Grey is the recording.",
                                 "То, что Timbre отдаёт дальше, ещё без сжатия. Серым — запись.")
                            : tr("What goes to the output. Over a wire and on the Mac's own speakers nothing is compressed. Grey is the recording.",
                                 "То, что уходит на выход. По проводу и на динамики Мака ничего не сжимается. Серым — запись."),
                  Strip(bars: snap.spectrumOut, color: Color.brand, ghost: snap.spectrumIn))
            if bluetooth, snap.rate > 0, snap.rate < LinkCodec.lowestRate {
                // the headset's microphone is in use: the Mac talks to it in its call mode, a phone-quality link
                stage("3", tr("After Bluetooth", "После Bluetooth"),
                      String(format: tr("The headphones are in call mode: an app or dictation is using their microphone, so the Mac sends them phone-quality sound (%.0f kHz, nothing above %.0f kHz), not music. Choose the Mac's own microphone in System Settings → Sound → Input and the music quality comes back.",
                                        "Наушники в режиме разговора: приложение или диктовка слушает их микрофон, поэтому Мак передаёт им звук телефонного качества (%.0f кГц, выше %.0f кГц ничего нет), а не музыку. Выберите микрофон самого Мака в «Системные настройки → Звук → Вход», и качество вернётся."),
                             snap.rate / 1000, snap.rate / 2000),
                      Strip(bars: snap.spectrumOut, color: .orange, labels: true))
            } else if bluetooth {
                stage("3", tr("After Bluetooth", "После Bluetooth"),
                      tr("An estimate: the same sound through AAC at 256 kbps, the usual Bluetooth link from a Mac. Orange is what the compression changed",
                         "Оценка: тот же звук через AAC 256 кбит/с, обычную связь Мака по Bluetooth. Оранжевым — что изменило сжатие")
                        + (snap.linkLossDb < -1 ? String(format: tr(": now %.0f dB below the music, about %@ times weaker. The codec is built to tuck it under the music itself.",
                                                                       ": сейчас на %.0f дБ тише музыки, примерно в %@ раз слабее. Кодек устроен так, чтобы прятать это под самой музыкой."),
                                                                 -snap.linkLossDb, Self.times(-snap.linkLossDb)) : "."),
                      Strip(bars: snap.spectrumLink, color: Color.brand, loss: snap.spectrumLoss, labels: true))
            }
            Text(tr("How the headphones or speakers themselves colour the sound can't be seen from the Mac: that takes a microphone at the ear.",
                    "Как сами наушники или колонки окрашивают звук, с Мака не видно: для этого нужен микрофон у уха."))
                .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .background(WindowVisibility { model.pathVisible = $0 })
        .onAppear { model.pathVisible = true }
        .onDisappear { model.pathVisible = false }
    }

    /// A level difference in dB as a power ratio, rounded to one leading digit: 30 dB -> "1000", 26 -> "400".
    static func times(_ db: Float) -> String {
        let ratio = pow(10, Double(db) / 10)
        let step = pow(10, floor(log10(max(ratio, 1))))
        let rounded = Int((ratio / step).rounded() * step)
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.groupingSeparator = "\u{202F}"
        f.usesGroupingSeparator = rounded >= 10000
        return f.string(from: NSNumber(value: rounded)) ?? "\(rounded)"
    }

    private func stage(_ number: String, _ title: String, _ note: String, _ strip: Strip) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(number + ". " + title).font(.system(size: 12.5, weight: .medium))
                Text(note).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .frame(width: 200, alignment: .leading)
            strip.frame(height: 64)
                .padding(6)
                .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.4)))
        }
    }

    /// One stage's spectrum: bars on the scale of the panel's picture, with the recording behind them or the
    /// link's change in front where given.
    struct Strip: View {
        var bars: [Float]
        var color: Color
        var ghost: [Float] = []
        var loss: [Float] = []
        var labels = false

        static let floorDb: Float = -78, topDb: Float = -12

        var body: some View {
            Canvas { ctx, size in
                let w = size.width, h = size.height
                func y(_ db: Float) -> CGFloat {
                    let t = (min(max(db, Self.floorDb), Self.topDb) - Self.floorDb) / (Self.topDb - Self.floorDb)
                    return h - CGFloat(t) * (h - 4)
                }
                for (f, s) in [(100.0, "100"), (1000.0, "1k"), (10000.0, "10k")] {
                    let x = SpectrumView.x(f, w)
                    var p = Path(); p.move(to: CGPoint(x: x, y: 0)); p.addLine(to: CGPoint(x: x, y: h))
                    ctx.stroke(p, with: .color(.secondary.opacity(0.15)), lineWidth: 0.5)
                    if labels { ctx.draw(Text(s).font(.system(size: 9)).foregroundColor(.secondary), at: CGPoint(x: x + 2, y: 5), anchor: .leading) }
                }
                let n = max(bars.count, 1)
                let barW = w / CGFloat(n)
                func fill(_ v: [Float], inset: CGFloat, _ shading: GraphicsContext.Shading) {
                    for i in 0..<min(n, v.count) {
                        let top = y(v[i])
                        guard h - top > 0.5 else { continue }
                        ctx.fill(Path(roundedRect: CGRect(x: CGFloat(i) * barW + inset, y: top, width: max(barW - 2 * inset, 1), height: h - top),
                                      cornerRadius: 1.2), with: shading)
                    }
                }
                fill(ghost, inset: 0.5, .color(.primary.opacity(0.13)))
                fill(bars, inset: 1.5, .color(color.opacity(color == .secondary ? 0.55 : 0.8)))
                fill(loss, inset: 1.5, .color(.orange))
            }
        }
    }
}
