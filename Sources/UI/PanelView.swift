import SwiftUI

/// The menu bar panel.
struct PanelView: View {
    @ObservedObject var model: AppModel
    var openWindow: (SettingsSection) -> Void = { _ in }

    private func legend(_ color: Color, _ text: String) -> some View {
        HStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 1.5).fill(color).frame(width: 7, height: 7)
            Text(text).font(.system(size: 9.5)).foregroundStyle(.secondary)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if !model.welcomed {
                WelcomeContent(model: model, compact: true)
            } else {
                if let b = model.banner, b != .welcome { BannerView(banner: b, model: model) }
                if model.enabled {
                    if model.isNewDevice, let d = model.device { NewDeviceCard(model: model, device: d) }
                    if model.engineState == .active || model.engineState == .waiting {
                        VStack(alignment: .leading, spacing: 5) {
                            SpectrumView(meters: model.meters, curve: averageCurve, active: model.tuning?.params.enabled == 1,
                                         comparing: model.comparing)
                                .frame(height: 92)
                            HStack(spacing: 10) {
                                legend(Color.primary.opacity(0.25), tr("as recorded", "в записи"))
                                legend(Color.brand, tr("after Timbre", "после Timbre"))
                                if model.tuning?.params.enabled == 1 {
                                    HStack(spacing: 4) {
                                        Capsule().fill(Color.primary.opacity(0.75)).frame(width: 10, height: 1.6)
                                        Text(tr("what it changes", "что меняет")).font(.system(size: 9.5)).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.quaternary.opacity(0.6)))
                    }
                    modes
                    if model.settings.manual { manualNote }
                    if let badges = model.tuning?.badges, !badges.isEmpty {
                        FlowLayout(spacing: 5) { ForEach(badges, id: \.self) { Pill(text: $0) } }
                    }
                    if let t = model.track, t.playing { NowPlayingCard(model: model, track: t) }
                }
            }
            UpdateLine(updater: model.updater)
            footer
        }
        .padding(14)
        .frame(width: 340)
        .tint(Color.brand)
        .background(WindowVisibility { visible in
            model.panelVisible = visible
            if !visible { model.comparing = false }
        })
        .onAppear { model.panelVisible = true }
        .onDisappear { model.panelVisible = false; model.comparing = false }
    }

    private var averageCurve: Curve? {
        guard let t = model.tuning else { return nil }
        return (t.curveL + t.curveR) * 0.5
    }

    // MARK: header

    private var header: some View {
        HStack(spacing: 10) {
            AppGlyph(size: 30, dimmed: !model.enabled || !model.welcomed)
            VStack(alignment: .leading, spacing: 1) {
                Text("Timbre").font(.system(size: 14, weight: .semibold))
                Text(statusLine).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if model.welcomed {
                Toggle("", isOn: Binding(get: { model.enabled }, set: { model.setEnabled($0) }))
                    .toggleStyle(AppSwitch())
                    .labelsHidden()
                    .controlSize(.small)
            }
        }
    }

    private var statusLine: String {
        guard model.welcomed else { return tr("Smart sound for your Mac", "Умный звук для Mac") }
        guard model.enabled else { return tr("Off: the sound plays as is", "Выключен: звук идёт как есть") }
        let dev = model.device?.name ?? tr("No output", "Нет вывода")
        switch model.engineState {
        case .active: return dev
        case .waiting: return model.permission == .authorized ? dev + tr(" · ready", " · ждёт звук") : dev
        case .pausedForCall: return tr("Paused for a call", "Пауза на звонок")
        case .unsupported, .failed: return dev
        case .off: return tr("Starting…", "Запускается…")
        }
    }

    // MARK: modes

    private var modes: some View {
        VStack(alignment: .leading, spacing: 6) {
            let cols = Array(repeating: GridItem(.flexible(), spacing: 5), count: 4)
            LazyVGrid(columns: cols, spacing: 5) {
                ForEach(SoundMode.allCases) { m in
                    ModeChip(mode: m, selected: model.settings.mode == m) { model.setMode(m) }
                }
            }
            Text(modeCaption)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var modeCaption: String {
        if model.settings.mode == .auto {
            let now = model.mode.title
            return model.modeReason.isEmpty ? tr("Now: \(now)", "Сейчас: \(now)") : tr("Now: \(now) · \(model.modeReason)", "Сейчас: \(now) · \(model.modeReason)")
        }
        return model.settings.mode.hint
    }

    // MARK: manual sound

    /// The knobs live in Settings → Sound; the panel only says they are in use.
    private var manualNote: some View {
        HStack(spacing: 6) {
            Image(systemName: "slider.horizontal.3").font(.system(size: 11)).foregroundStyle(.secondary)
            Text(tr("Sound set by hand", "Звук настроен вручную")).font(.system(size: 11)).foregroundStyle(.secondary)
            Spacer()
            Button(tr("Change", "Изменить")) { openWindow(.sound) }
                .buttonStyle(.link)
                .font(.system(size: 11))
        }
    }

    // MARK: footer

    private var footer: some View {
        HStack(spacing: 8) {
            if model.welcomed && model.enabled && model.engineState == .active {
                HoldButton(pressed: $model.comparing) {
                    Label(model.comparing ? tr("Original", "Оригинал") : tr("Hold: original", "Держать: как было"),
                          systemImage: model.comparing ? "ear" : "hand.tap")
                        .font(.system(size: 12))
                }
                .frame(maxWidth: 170)
            }
            Spacer()
            Button { openWindow(.sound) } label: { Image(systemName: "gearshape") }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help(tr("Settings", "Настройки"))
            Button { NSApp.terminate(nil) } label: { Image(systemName: "power") }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help(tr("Quit Timbre", "Выйти из Timbre"))
        }
        .font(.system(size: 13))
    }
}

/// One quiet line when GitHub has a newer release; the download stays the listener's click.
struct UpdateLine: View {
    @ObservedObject var updater: Updater
    var body: some View {
        if let r = updater.available {
            Button { NSWorkspace.shared.open(r.page) } label: {
                Label(tr("Timbre \(r.version) is out: download", "Вышел Timbre \(r.version): скачать"), systemImage: "arrow.down.circle")
                    .font(.system(size: 12))
            }
            .buttonStyle(.borderless)
            .foregroundStyle(Color.brand)
        }
    }
}

struct ModeChip: View {
    let mode: SoundMode
    let selected: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: mode.symbol).font(.system(size: 13, weight: .medium))
                Text(mode.title).font(.system(size: 10.5, weight: selected ? .semibold : .regular)).lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(selected ? Color.brand : Color.secondary.opacity(0.1)))
            .foregroundStyle(selected ? Color.white : Color.primary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(mode.hint)
    }
}

// MARK: banners

struct BannerView: View {
    let banner: AppModel.Banner
    @ObservedObject var model: AppModel

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 15))
                .foregroundStyle(tint)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 12, weight: .semibold))
                Text(text).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if banner == .permissionDenied {
                    Button(tr("Open Privacy settings", "Открыть настройки доступа")) { model.openPrivacySettings() }
                        .controlSize(.small)
                        .padding(.top, 2)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(tint.opacity(0.1)))
    }

    private var symbol: String {
        switch banner {
        case .waitingForSound: return "play.circle"
        case .permissionDenied: return "lock.circle"
        case .call: return "phone.circle"
        case .unsupported: return "questionmark.circle"
        case .failed: return "exclamationmark.triangle"
        case .off, .welcome: return "power.circle"
        }
    }
    private var tint: Color {
        switch banner {
        case .permissionDenied, .failed: return .orange
        case .call: return .green
        default: return Color.brand
        }
    }
    private var title: String {
        switch banner {
        case .waitingForSound: return tr("Play something", "Включите любой звук")
        case .permissionDenied: return tr("No access to system audio", "Нет доступа к системному звуку")
        case .call(let who): return tr("Paused for your call in \(model.callName(who))", "Пауза: идёт звонок в \(model.callName(who))")
        case .unsupported: return tr("This output is left alone", "Это устройство не трогаю")
        case .failed: return tr("Can't connect to the sound", "Не получилось подключиться к звуку")
        case .off: return tr("Timbre is off", "Timbre выключен")
        case .welcome: return ""
        }
    }
    private var text: String {
        switch banner {
        case .waitingForSound:
            return tr("Timbre takes over as soon as sound plays. If macOS asks about recording system audio, click Allow: nothing is recorded or sent anywhere, the sound is only processed on this Mac.",
                      "Timbre подключится, как только заиграет звук. Если macOS спросит про запись системного звука, нажмите «Разрешить»: ничего не записывается и не уходит с Mac, звук только обрабатывается.")
        case .permissionDenied:
            return tr("Privacy & Security → Screen & System Audio Recording → System Audio Recording Only → turn on Timbre. Until then the sound plays as is.",
                      "Конфиденциальность и безопасность → Запись экрана и системного звука → Только запись системного звука → включите Timbre. Пока доступа нет, звук идёт как есть.")
        case .call:
            return tr("The sound plays as is so the other side hears no echo. Timbre comes back after the call.",
                      "Звук идёт как есть, чтобы собеседник не слышал эха. После звонка Timbre включится сам.")
        case .unsupported(let why):
            return why + tr(". Choose your speakers or headphones directly as the output.", ". Выберите колонки или наушники напрямую как устройство вывода.")
        case .failed(let why):
            return why + tr(". Trying again…", ". Пробую ещё раз…")
        case .off:
            return tr("The sound plays exactly as before.", "Звук идёт ровно как без него.")
        case .welcome: return ""
        }
    }
}

// MARK: new device

struct NewDeviceCard: View {
    @ObservedObject var model: AppModel
    let device: OutputDevice

    var body: some View {
        Card(padding: 10) {
            VStack(alignment: .leading, spacing: 8) {
                Text(tr("New output: \(device.name). What is it?", "Новое устройство: \(device.name). Что это?"))
                    .font(.system(size: 12, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 5) {
                    ForEach(DeviceKind.allCases) { k in
                        Button { model.confirmKind(k) } label: {
                            VStack(spacing: 3) {
                                Image(systemName: k.symbol).font(.system(size: 14))
                                Text(k.shortTitle).font(.system(size: 10)).lineLimit(1)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 7).fill(k == model.settings.kind ? Color.brand.opacity(0.2) : Color.secondary.opacity(0.1)))
                            .overlay(RoundedRectangle(cornerRadius: 7).stroke(k == model.settings.kind ? Color.brand : .clear, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                    }
                }
                Text(tr("Guessed: \(model.settings.kind.title). The sound is tuned for it.", "Похоже на: \(model.settings.kind.title.lowercased()). Звук настроен под это."))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
        }
    }
}

extension DeviceKind {
    var shortTitle: String {
        switch self {
        case .laptop: return tr("Mac", "Mac")
        case .headphones: return tr("Headphones", "Наушники")
        case .speaker: return tr("Speaker", "Колонка")
        case .external: return tr("Wired / TV", "Провод/ТВ")
        }
    }
}

// MARK: now playing

struct NowPlayingCard: View {
    @ObservedObject var model: AppModel
    let track: NowPlaying.Track

    var body: some View {
        Card(padding: 10) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: "music.note")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color.brand)
                        .frame(width: 26, height: 26)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.brand.opacity(0.15)))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(track.title).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                        Text([track.artist, track.genre].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                if model.artistKey != nil {
                    Toggle(isOn: Binding(get: { model.artistOverride }, set: { model.setArtistOverride($0) })) {
                        Text(tr("Own settings for \(track.artist)", "Свои настройки для \(track.artist)"))
                            .font(.system(size: 11))
                            .lineLimit(1)
                    }
                    .toggleStyle(AppSwitch())
                    .controlSize(.mini)
                }
            }
        }
    }
}
