import SwiftUI

enum SettingsSection: String, CaseIterable, Identifiable {
    case sound, hearing, room, smart, about
    var id: String { rawValue }
    var title: String {
        switch self {
        case .sound: return tr("Sound", "Звук")
        case .hearing: return tr("Hearing", "Слух")
        case .room: return tr("Room", "Комната")
        case .smart: return tr("Smart", "Умные функции")
        case .about: return tr("About", "О программе")
        }
    }
    var symbol: String {
        switch self {
        case .sound: return "slider.vertical.3"
        case .hearing: return "ear"
        case .room: return "house"
        case .smart: return "sparkles"
        case .about: return "info.circle"
        }
    }
}

struct SettingsView: View {
    @ObservedObject var model: AppModel
    @Binding var section: SettingsSection

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    AppGlyph(size: 22, dimmed: !model.enabled)
                    Text("Timbre").font(.system(size: 13, weight: .semibold))
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
                ForEach(SettingsSection.allCases) { s in
                    Button { section = s } label: {
                        Label(s.title, systemImage: s.symbol)
                            .font(.system(size: 12.5))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 6).fill(section == s ? Color.brand.opacity(0.18) : .clear))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
            }
            .padding(12)
            .frame(width: 190)
            .background(Color.secondary.opacity(0.06))
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(section.title).font(.system(size: 20, weight: .bold))
                    switch section {
                    case .sound: SoundSettings(model: model)
                    case .hearing: HearingSettings(model: model)
                    case .room: RoomSettings(model: model)
                    case .smart: SmartSettings(model: model)
                    case .about: AboutSettings(model: model)
                    }
                }
                .padding(22)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(minWidth: 720, minHeight: 560)
        .tint(Color.brand)
    }
}

// MARK: Sound

struct SoundSettings: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let d = model.device {
                Card {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Image(systemName: model.settings.kind.symbol).font(.system(size: 18)).foregroundStyle(Color.brand).frame(width: 26)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(d.name).font(.system(size: 13, weight: .semibold))
                                Text(tr("Current output", "Сейчас играет сюда")).font(.system(size: 11)).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Picker("", selection: Binding(get: { model.settings.kind }, set: { model.confirmKind($0) })) {
                                ForEach(DeviceKind.allCases) { Text($0.title).tag($0) }
                            }
                            .labelsHidden()
                            .frame(width: 220)
                        }
                        if model.settings.kind == .headphones {
                            HStack {
                                Text(tr("Headphone type", "Вид наушников")).font(.system(size: 12))
                                Spacer()
                                Picker("", selection: Binding(get: { model.settings.fit }, set: { v in model.updateSettings { $0.fit = v } })) {
                                    ForEach(HeadphoneFit.allCases) { Text($0.title).tag($0) }
                                }
                                .pickerStyle(.segmented)
                                .labelsHidden()
                                .frame(width: 260)
                            }
                            Text(tr("Closed over-ear headphones play deep bass on their own: Timbre adds none there and keeps the rest.",
                                    "Закрытые накладные наушники сами играют глубокий бас: там Timbre его не добавляет, остальное остаётся."))
                                .font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                        if model.settings.kind == .speaker {
                            HStack {
                                Text(tr("Speaker size", "Размер колонки")).font(.system(size: 12))
                                Spacer()
                                Picker("", selection: Binding(get: { model.settings.size }, set: { v in model.updateSettings { $0.size = v } })) {
                                    ForEach(SpeakerSize.allCases) { Text($0.title).tag($0) }
                                }
                                .pickerStyle(.segmented)
                                .labelsHidden()
                                .frame(width: 260)
                            }
                            Text(tr("Small speakers can't play deep bass: Timbre adds its harmonics instead, so you hear it without the speaker rattling.",
                                    "Маленькие колонки не играют низкий бас: Timbre добавляет его гармоники, бас слышен, а колонка не хрипит."))
                                .font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(tr("What Timbre does now", "Что Timbre делает сейчас")).sectionTitle()
                if let t = model.tuning {
                    let lines: [CurveChart.Line] = model.settings.kind == .headphones && t.curveL.db != t.curveR.db
                        ? [.init(curve: t.curveL, color: Color.brand, label: tr("Left", "Левое")), .init(curve: t.curveR, color: .orange, label: tr("Right", "Правое"))]
                        : [.init(curve: t.curveL, color: Color.brand, label: "")]
                    CurveChart(lines: lines, range: CurveChart.autoRange(t.curveL, t.curveR)).frame(height: 150)
                    let extras = beyondCurve(t)
                    if !extras.isEmpty {
                        (Text(tr("Beyond the curve: ", "Кроме кривой: ")).foregroundColor(.secondary)
                         + Text(extras.joined(separator: " · ")).foregroundColor(Color.brand))
                            .font(.system(size: 11.5, weight: .medium))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Text(tr("Bass below what the speaker can play is shown flat: it comes back as harmonics, not as a boost. Note the scale: the curve is gentle on purpose.",
                        "Бас ниже возможностей динамика на графике ровный: он возвращается гармониками, а не подъёмом. Смотрите на шкалу: кривая мягкая нарочно."))
                    .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text(tr("Signal path", "Путь звука")).sectionTitle()
                SignalPathView(model: model, meters: model.meters)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text(tr("Corrections", "Поправки")).sectionTitle()
                Toggle(isOn: Binding(get: { model.settings.loudnessComp }, set: { v in model.updateSettings { $0.loudnessComp = v } })) {
                    toggleText(tr("Loudness compensation", "Тонкомпенсация"),
                               tr("At low volume the ear loses bass and treble: Timbre adds them back, more the quieter it is.",
                                  "На тихой громкости ухо теряет бас и верх: Timbre возвращает их, чем тише, тем больше."))
                }
                Toggle(isOn: Binding(get: { model.settings.adaptive }, set: { v in model.updateSettings { $0.adaptive = v } })) {
                    toggleText(tr("Follow the track", "Подстройка под трек"),
                               tr("Listens to each song and gently evens out its balance (up to ±2.5 dB).",
                                  "Слушает каждую песню и мягко выравнивает её баланс (до ±2,5 дБ)."))
                }
                Toggle(isOn: Binding(get: { model.prefs.keepVolume }, set: { v in model.updatePrefs { $0.keepVolume = v } })) {
                    toggleText(tr("Keep the volume", "Не терять громкость"),
                               String(format: tr("To keep loud songs clean Timbre plays up to %.0f dB below the original and raises the Mac's volume by the same, so switching it on doesn't make music quieter. If the volume is already at the top, very low on Bluetooth, or can't be changed, Timbre stays a little quieter. The volume goes back when Timbre stops.",
                                  "Чтобы громкие песни не хрипели, Timbre играет до %.0f дБ тише оригинала и на столько же поднимает громкость Мака: с ним музыка не становится тише. Если громкость уже на максимуме, совсем низкая на Bluetooth или не меняется, с Timbre чуть тише. Громкость возвращается, когда Timbre останавливается."), Composer.headroomTop(kind: model.settings.kind)))
                }
                if model.settings.room != nil {
                    Toggle(isOn: Binding(get: { model.settings.useRoom }, set: { v in model.updateSettings { $0.useRoom = v } })) {
                        toggleText(tr("Room correction", "Поправка комнаты"), tr("From your measurement for this output.", "По вашему замеру для этого устройства."))
                    }
                }
                if model.settings.kind == .headphones, model.hearing != nil {
                    Toggle(isOn: Binding(get: { model.settings.useHearing }, set: { v in model.updateSettings { $0.useHearing = v } })) {
                        toggleText(tr("Hearing correction", "Поправка слуха"), tr("From your hearing test.", "По вашей проверке слуха."))
                    }
                }
            }
            .toggleStyle(AppSwitch())
            .controlSize(.small)

            if !model.settings.manual && model.settings.kind != .speaker { spaceSection }   // a wireless speaker gets no width

            manualSection

            if model.rememberedDevices.count > 1 || (model.rememberedDevices.first.map { $0.key != model.deviceKey } ?? false) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(tr("Remembered outputs", "Запомненные устройства")).sectionTitle()
                    ForEach(model.rememberedDevices, id: \.key) { d in
                        HStack {
                            Image(systemName: d.settings.kind.symbol).frame(width: 20).foregroundStyle(.secondary)
                            Text(d.name).font(.system(size: 12))
                            if d.key == model.deviceKey { Pill(text: tr("now", "сейчас")) }
                            Spacer()
                            Text(d.settings.kind.title).font(.system(size: 11)).foregroundStyle(.secondary)
                            Button { model.forgetDevice(d.key) } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.borderless)
                                .foregroundStyle(.tertiary)
                                .help(tr("Forget", "Забыть"))
                        }
                    }
                }
            }
        }
    }

    /// The one choice left outside manual tuning: how wide. How much Timbre does is its own call (Composer.dose).
    /// Heard live.
    private var spaceSection: some View {
        let preset = DeviceSettings.preset(for: model.settings.kind).space
        let headphones = model.settings.kind == .headphones
        let pure = model.mode == .pure
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(tr("Move it while music plays, the change is heard at once.", "Двигайте, пока играет музыка: изменение слышно сразу."))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
                Button(tr("Default", "По умолчанию")) { model.setSpaceChoice(nil) }
                    .controlSize(.small)
                    .disabled(model.settings.spaceChoice == nil)
            }
            VStack(alignment: .leading, spacing: 4) {
                Group {
                    MacroRow(symbol: headphones ? "person.and.background.dotted" : "arrow.left.and.right",
                             title: tr("Space", "Объём"),
                             value: Binding(get: { model.macros.space }, set: { model.setSpaceChoice($0) }))
                        .disabled(spaceIdle).opacity(spaceIdle ? 0.45 : 1)
                    Text(spaceIdle
                         ? (pure ? tr("Not used in Pure mode: the sound plays as it is.", "В режиме «Чистый» не действует: звук идёт как есть.")
                                 : tr("Not used in Voice mode: speech stays in the middle.", "В режиме «Голос» не действует: речь остаётся в центре."))
                         : model.settings.kind == .speaker
                         ? tr("A light sense of room around the speaker; 0 is the speaker as it is. Default \(Int(preset * 100)).",
                              "Лёгкое ощущение пространства вокруг колонки; 0 — колонка как есть. По умолчанию \(Int(preset * 100)).")
                         : headphones
                         ? tr("How far from your head the sound seems; 0 is the headphones as they are. Default \(Int(preset * 100)).",
                              "Насколько звук отходит от головы; 0 — наушники как есть. По умолчанию \(Int(preset * 100)).")
                         : tr("How wide the sound spreads beyond the speakers, voices stay in the middle; 0 is the speakers as they are. Default \(Int(preset * 100)).",
                              "Насколько звук шире динамиков, голос остаётся в центре; 0 — динамики как есть. По умолчанию \(Int(preset * 100))."))
                        .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 26)
                }
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.4)))
        }
    }

    /// What the chart can't draw: harmonics, width, room, and the level kept in reserve.
    private func beyondCurve(_ t: Tuning) -> [String] {
        let p = t.params
        var out: [String] = []
        func pct(_ v: Float) -> Int { Int((v * 100).rounded()) }
        if p.vbassAmount > 0.03 { out.append(tr("bass harmonics \(pct(p.vbassAmount)) %", "гармоники баса \(pct(p.vbassAmount)) %")) }
        if p.exciterAmount > 0.03 { out.append(tr("air \(pct(p.exciterAmount)) %", "воздух \(pct(p.exciterAmount)) %")) }
        if p.spreadAmount > 0.03 { out.append(tr("space \(pct(p.spreadAmount)) %", "объём \(pct(p.spreadAmount)) %")) }
        if p.width > 1.03 { out.append(tr("width +\(pct(p.width - 1)) %", "ширина +\(pct(p.width - 1)) %")) }
        if p.spatialAmount > 0.03 { out.append(tr("out of the head \(pct(p.spatialAmount)) %", "вне головы \(pct(p.spatialAmount)) %")) }
        if p.ambience > 0.03 { out.append(tr("room \(pct(p.ambience)) %", "комната \(pct(p.ambience)) %")) }
        if model.headroomShown >= 0.2 {
            out.append(tr(String(format: "reserve %.1f dB", model.headroomShown), String(format: "запас %.1f дБ", model.headroomShown).replacingOccurrences(of: ".", with: ",")))
        }
        return out
    }

    /// Pure mode, and Voice outside headphones, leave the width alone.
    private var spaceIdle: Bool {
        model.mode == .pure || (model.mode == .voice && model.settings.kind != .headphones)
    }

    /// The knobs and the equalizer, used only when the sound is set by hand.
    @ViewBuilder private var manualSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(tr("Manual tuning", "Ручная настройка")).sectionTitle()
            Toggle(isOn: Binding(get: { model.settings.manual }, set: { model.setManual($0) })) {
                toggleText(tr("Set the sound by hand", "Настраивать звук вручную"),
                           tr("Off: Timbre picks the sound for this output itself and keeps adjusting it to what plays. On: the knobs below, and settings per artist in the panel.",
                              "Выключено: Timbre сам подбирает звук для этого устройства и подстраивает его под то, что играет. Включено: ручки ниже и свои настройки для артистов в панели."))
            }
            .toggleStyle(AppSwitch())
            .controlSize(.small)
            if model.settings.manual {
                knobs
                HStack {
                    Text(tr("Equalizer", "Эквалайзер")).font(.system(size: 12, weight: .semibold))
                    Spacer()
                    Button(tr("Reset", "Сбросить")) { model.updateSettings { $0.manualEQ = [Double](repeating: 0, count: ManualEQ.freqs.count) } }
                        .controlSize(.small)
                        .disabled(model.settings.manualEQ.allSatisfy { $0 == 0 })
                }
                .padding(.top, 6)
                    Text(tr("On top of everything else. Double-click a band to zero it.", "Поверх всего остального. Двойной щелчок обнуляет полосу."))
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                    HStack(spacing: 0) {
                        ForEach(0..<ManualEQ.freqs.count, id: \.self) { i in
                            VStack(spacing: 4) {
                                Text(String(format: "%+.1f", model.settings.manualEQ[i]))
                                    .font(.system(size: 9.5).monospacedDigit()).foregroundStyle(.secondary)
                                VerticalSlider(value: Binding(get: { model.settings.manualEQ[i] },
                                                              set: { v in model.updateSettings { $0.manualEQ[i] = v } }))
                                    .frame(height: 120)
                                Text(ManualEQ.labels[i]).font(.system(size: 10)).foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity)
                        }
                    }
                    .padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.4)))
            }
        }
    }

    private var knobs: some View {
        func bind(_ kp: WritableKeyPath<Macros, Double>) -> Binding<Double> {
            Binding(get: { model.macros[keyPath: kp] }, set: { var x = model.macros; x[keyPath: kp] = $0; model.setMacros(x) })
        }
        let pure = model.mode == .pure
        return VStack(spacing: 6) {
            MacroRow(symbol: "speaker.wave.3.fill", title: tr("Bass", "Бас"), value: bind(\.bass), bipolar: true)
            MacroRow(symbol: "sparkles", title: tr("Clarity", "Чёткость"), value: bind(\.clarity), bipolar: true)
            MacroRow(symbol: model.settings.kind == .headphones ? "person.and.background.dotted" : "arrow.left.and.right",
                     title: tr("Space", "Объём"), value: bind(\.space))
            MacroRow(symbol: "bolt.fill", title: tr("Energy", "Плотность"), value: bind(\.energy))
            if model.artistOverride, let t = model.track {
                Text(tr("Saved for \(t.artist) while it plays.", "Сохраняется для \(t.artist), пока он играет."))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.4)))
        .disabled(pure)
        .opacity(pure ? 0.45 : 1)
    }

}

/// Label of a settings switch: title + explanation, stretched so every switch lines up on the right.
func toggleText(_ title: String, _ detail: String) -> some View {
    VStack(alignment: .leading, spacing: 1) {
        Text(title).font(.system(size: 12.5))
        if !detail.isEmpty {
            Text(detail).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.trailing, 24)

}

// MARK: Smart

struct SmartSettings: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 10) {
                Toggle(isOn: Binding(get: { model.prefs.noiseAdaptation }, set: { model.setNoiseAdaptation($0) })) {
                    toggleText(tr("Adapt to noise around", "Подстраиваться под шум вокруг"),
                               tr("The built-in microphone measures the noise level (only the level, nothing is recorded). In a noisy place voices and details come forward. The orange microphone dot stays on while this works.",
                                  "Встроенный микрофон измеряет уровень шума (только уровень, ничего не записывается). В шумном месте голоса и детали выходят вперёд. Пока это работает, горит оранжевая точка микрофона."))
                }
                if model.prefs.noiseAdaptation {
                    HStack(spacing: 8) {
                        Text(tr("Noise now", "Шум сейчас")).font(.system(size: 11)).foregroundStyle(.secondary)
                        ProgressView(value: model.noiseFactor).frame(width: 160)
                        Text(noiseWord).font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    .padding(.leading, 4)
                }
                if model.micPermissionDenied {
                    HStack {
                        Text(tr("No access to the microphone.", "Нет доступа к микрофону.")).font(.system(size: 11)).foregroundStyle(.orange)
                        Button(tr("Open settings", "Открыть настройки")) { model.openMicrophoneSettings() }.controlSize(.small)
                    }
                }
                if let p = model.micProblem { Text(p).font(.system(size: 11)).foregroundStyle(.orange) }

                Toggle(isOn: Binding(get: { model.prefs.pauseForCalls }, set: { v in model.updatePrefs { $0.pauseForCalls = v } })) {
                    toggleText(tr("Step aside during calls", "Не мешать во время звонков"),
                               tr("When Zoom, FaceTime, Telegram or another call app uses the microphone, the sound plays as is so the other side hears no echo.",
                                  "Когда Zoom, FaceTime, Telegram или другое приложение для звонков включает микрофон, звук идёт как есть, чтобы собеседник не слышал эха."))
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                Text(tr("Spotify and Apple Music", "Spotify и Apple Music")).sectionTitle()
                Text(tr("Timbre sees what plays in Spotify and Music (no login needed): the panel shows the track, the sound follows it, and with manual tuning you can keep your own settings per artist.",
                        "Timbre видит, что играет в Spotify и Музыке (вход не нужен): в панели виден трек, звук подстраивается под него, а при ручной настройке можно запомнить свои настройки для артиста."))
                    .font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Toggle(isOn: Binding(get: { model.prefs.artistMemory }, set: { v in model.updatePrefs { $0.artistMemory = v } })) {
                    toggleText(tr("Remember settings per artist", "Запоминать настройки для артистов"), tr("With manual tuning (Sound): switch in the panel while a song plays.", "При ручной настройке (раздел «Звук»): переключатель в панели, пока играет песня."))
                }
                Toggle(isOn: Binding(get: { model.prefs.genreLookup }, set: { v in model.updatePrefs { $0.genreLookup = v } })) {
                    toggleText(tr("Look up artists' genres online", "Узнавать жанр артиста в интернете"),
                               tr("Spotify doesn't tell the genre, and Music sometimes doesn't either. Timbre can ask the public iTunes catalogue; only the artist's name is sent.",
                                  "Spotify не сообщает жанр, а Музыка иногда тоже. Timbre может спросить открытый каталог iTunes, туда уходит только имя артиста."))
                }
                if !model.artistEntries.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(model.artistEntries, id: \.key) { a in
                            HStack {
                                Image(systemName: a.kind.symbol).foregroundStyle(.secondary).frame(width: 18)
                                Text(a.artist.capitalized).font(.system(size: 12))
                                Spacer()
                                Button { model.forgetArtist(a.key) } label: { Image(systemName: "xmark.circle.fill") }
                                    .buttonStyle(.borderless).foregroundStyle(.tertiary)
                            }
                        }
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.4)))
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                Text(tr("Games", "Игры")).sectionTitle()
                Text(tr("Games are recognised by themselves, including Windows games in Uncork, CrossOver and Steam: the Games mode brings footsteps and directions forward.",
                        "Игры узнаются сами, в том числе Windows-игры в Uncork, CrossOver и Steam: режим «Игры» выводит вперёд шаги и направление."))
                    .font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 10) {
                Text(tr("App", "Приложение")).sectionTitle()
                Toggle(isOn: Binding(get: { model.launchAtLogin }, set: { model.launchAtLogin = $0 })) {
                    toggleText(tr("Open at login", "Открывать при входе"), tr("Timbre lives in the menu bar.", "Timbre живёт в строке меню."))
                }
                Toggle(isOn: Binding(get: { model.prefs.showInDock }, set: { v in model.updatePrefs { $0.showInDock = v } })) {
                    toggleText(tr("Show in the Dock", "Показывать в Dock"), "")
                }
            }
        }
        .toggleStyle(AppSwitch())
        .controlSize(.small)
    }

    private var noiseWord: String {
        let f = model.noiseFactor
        if f < 0.15 { return tr("quiet", "тихо") }
        if f < 0.5 { return tr("some noise", "немного шумно") }
        if f < 0.8 { return tr("noisy", "шумно") }
        return tr("very noisy", "очень шумно")
    }
}

// MARK: About

/// About → updates: what GitHub said last, a button to ask now, and the daily check's switch.
struct UpdateRow: View {
    @ObservedObject var updater: Updater
    @ObservedObject var model: AppModel
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
        HStack(spacing: 10) {
            if let r = updater.available {
                Button(tr("Download Timbre \(r.version)", "Скачать Timbre \(r.version)")) { NSWorkspace.shared.open(r.page) }
            } else {
                Button(tr("Check for updates", "Проверить обновления")) { updater.check(manual: true) }
            }
            if !updater.lastResult.isEmpty {
                Text(updater.lastResult).font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
        Toggle(tr("Check for a new version once a day", "Раз в день проверять новую версию"),
               isOn: Binding(get: { model.prefs.checkUpdates }, set: { v in model.updatePrefs { $0.checkUpdates = v } }))
            .font(.system(size: 12))
        }
        .controlSize(.small)
    }
}

struct AboutSettings: View {
    @ObservedObject var model: AppModel
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                AppGlyph(size: 56)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Timbre").font(.system(size: 18, weight: .bold))
                    Text(tr("Version \(Self.version)", "Версия \(Self.version)")).foregroundStyle(.secondary)
                }
            }
            Text(tr("Everything runs on this Mac: the sound is processed in real time and never recorded or sent anywhere. Timbre goes online only to ask GitHub once a day whether there is a new version (you can turn that off below) and, if you turn it on, to look up artists' genres.",
                    "Всё работает на этом Mac: звук обрабатывается на лету, не записывается и никуда не отправляется. В сеть Timbre ходит, только чтобы раз в день спросить у GitHub, нет ли новой версии (это можно выключить ниже), и, если включить, чтобы узнать жанр артиста."))
                .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            SwiftUI.Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                row(tr("Output", "Устройство"), model.device?.name ?? "—")
                row(tr("State", "Состояние"), stateText)
                row(tr("Sample rate", "Частота"), "\(Int(model.engine.sampleRate)) " + tr("Hz", "Гц"))
                row(tr("Added delay", "Задержка"), model.engine.latencyMs > 0 ? String(format: tr("%.1f ms", "%.1f мс"), model.engine.latencyMs) : "—")
                if let s = model.engine.hostStats() {
                    row(tr("Processor load", "Нагрузка"), String(format: "%.1f %%", s.load * 100))
                }
            }
            .font(.system(size: 12))
            UpdateRow(updater: model.updater, model: model)
            HStack {
                Button(tr("Show log", "Показать журнал")) { NSWorkspace.shared.activateFileViewerSelecting([Log.url]) }
                Button(tr("Restart sound engine", "Перезапустить звук")) { model.setEnabled(false); model.setEnabled(true) }
                    .disabled(!model.enabled)
            }
            .controlSize(.small)
        }
    }

    static var version: String { (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "dev" }

    private var stateText: String {
        switch model.engineState {
        case .off: return tr("off", "выключен")
        case .waiting: return tr("waiting for sound", "ждёт звук")
        case .active: return tr("working", "работает")
        case .pausedForCall: return tr("paused for a call", "пауза на звонок")
        case .unsupported(let w): return w
        case .failed(let w): return w
        }
    }

    private func row(_ k: String, _ v: String) -> some View {
        GridRow {
            Text(k).foregroundStyle(.secondary)
            Text(v)
        }
    }
}
