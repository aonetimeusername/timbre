import SwiftUI

/// Plays three sweeps and records them with the built-in microphone, then works out the correction.
final class RoomCalibrationRunner: ObservableObject {
    enum Phase: Equatable { case ready, noise, sweep(Int), analyzing, done, failed(String) }
    @Published private(set) var phase: Phase = .ready
    @Published private(set) var result: RoomCorrection?

    private let model: AppModel
    private let mic = MicCapture()
    private var cancelled = false
    static let sweeps = 3

    init(model: AppModel) { self.model = model }

    deinit { cancelled = true }

    var running: Bool {
        switch phase {
        case .noise, .sweep, .analyzing: return true
        default: return false
        }
    }

    func start() {
        cancelled = false
        result = nil
        MicCapture.requestPermission { [weak self] ok in
            guard let self else { return }
            guard ok else {
                self.phase = .failed(tr("No access to the microphone. Allow it in System Settings → Privacy & Security → Microphone.",
                                        "Нет доступа к микрофону. Разрешите его в Системных настройках → Конфиденциальность и безопасность → Микрофон."))
                return
            }
            Task { @MainActor in await self.run() }
        }
    }

    func cancel() { cancelled = true }

    @MainActor
    private func run() async {
        guard MicCapture.builtInMic() != nil else { phase = .failed(RoomMath.Failure.noMicrophone.localizedDescription); return }
        do { mic.keep = true; try mic.start() } catch { phase = .failed(error.localizedDescription); return }
        model.beginTest()
        defer { mic.stop(); mic.keep = false; mic.clear(); model.endTest() }
        let fs = model.engine.sampleRate
        let device = model.deviceKey
        let sweep = RoomMath.sweep(rate: fs)
        var stereo = [Float](repeating: 0, count: sweep.count * 2)
        for i in 0..<sweep.count { stereo[2 * i] = sweep[i]; stereo[2 * i + 1] = sweep[i] }

        func wait(_ s: Double) async -> Bool {
            try? await Task.sleep(nanoseconds: UInt64(s * 1e9))
            return !cancelled && model.deviceKey == device && model.canPlayTests
        }
        phase = .noise
        guard await wait(0.4) else { phase = .ready; return }
        mic.clear()
        guard await wait(RoomMath.captureSeconds) else { phase = .ready; return }
        let noise = mic.take()
        var captures: [[Float]] = []
        for i in 1...Self.sweeps {
            phase = .sweep(i)
            mic.clear()
            guard await wait(RoomMath.preRoll) else { phase = .ready; return }
            let queued = model.queueSamples(stereo)
            if queued < sweep.count { Log.write("room: only \(queued) of \(sweep.count) sweep frames queued") }
            guard await wait(RoomMath.sweepSeconds + RoomMath.tail) else { phase = .ready; return }
            captures.append(mic.take())
            guard await wait(0.3) else { phase = .ready; return }
        }
        phase = .analyzing
        let rate = mic.sampleRate
        let outcome: Result<RoomCorrection, Error> = await Task.detached(priority: .userInitiated) {
            do {
                let len = Int(RoomMath.captureSeconds * rate)
                let m = try RoomMath.measure(captures: captures.map { Array($0.prefix(len)) }, noise: Array(noise.prefix(len)), rate: rate)
                return .success(RoomMath.correction(m))
            } catch { return .failure(error) }
        }.value
        switch outcome {
        case .success(let c):
            result = c
            phase = .done
            Log.write(String(format: "room: measured, low limit %.0f Hz, %d cuts, quality %.2f", c.lowLimitHz, c.bells.count, c.quality))
        case .failure(let e):
            phase = .failed(e.localizedDescription)
            Log.write("room: failed: \(e.localizedDescription)")
        }
    }

    func save() {
        if let r = result { model.setRoom(r) }
        phase = .ready
    }

    func discard() { phase = .ready; result = nil }
}

struct RoomSettings: View {
    @ObservedObject var model: AppModel
    @StateObject private var runner: RoomCalibrationRunner

    init(model: AppModel) {
        self.model = model
        _runner = StateObject(wrappedValue: RoomCalibrationRunner(model: model))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if model.settings.kind == .headphones && runner.phase == .ready {
                notice(tr("For speakers", "Для колонок"),
                       tr("The room measurement is for speakers and the Mac's own speakers. For headphones there is the hearing test.",
                          "Замер комнаты нужен для колонок и динамиков Mac. Для наушников есть проверка слуха."))
            } else {
                switch runner.phase {
                case .ready:
                    intro
                    if let r = model.settings.room { roomView(r, saved: true) }
                case .noise, .sweep, .analyzing:
                    progressView
                case .done:
                    if let r = runner.result {
                        roomView(r, saved: false)
                        HStack {
                            Button(tr("Use it", "Применить")) { runner.save() }.keyboardShortcut(.defaultAction)
                            Button(tr("Discard", "Не сохранять")) { runner.discard() }
                        }
                    }
                case .failed(let why):
                    notice(tr("Didn't work", "Не получилось"), why)
                    Button(tr("Try again", "Попробовать снова")) { runner.start() }
                }
            }
        }
        .onDisappear { if runner.running { runner.cancel() } }
    }

    private var intro: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(tr("Every room adds its own boom: some bass notes ring longer than others, depending on the walls and where the speaker stands. Timbre plays three short sweeps, listens with the Mac's microphone and calms the notes that boom.",
                    "Каждая комната добавляет свой гул: одни басовые ноты звенят дольше других, это зависит от стен и того, где стоит колонка. Timbre сыграет три коротких свипа, послушает микрофоном Mac и успокоит ноты, которые гудят."))
                .font(.system(size: 12.5)).fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 5) {
                bullet(tr("Put the Mac where you usually listen from.", "Поставьте Mac туда, где обычно слушаете."))
                bullet(tr("Set your usual volume. It takes about 25 seconds and needs quiet in the room.",
                          "Поставьте обычную громкость. Займёт около 25 секунд, в комнате нужна тишина."))
                bullet(tr("Only the bass gets real cuts. Above it Timbre changes at most ±2 dB: the Mac's microphone is not a lab microphone.",
                          "Настоящие вырезы только в басу. Выше Timbre меняет не больше ±2 дБ: микрофон Mac не лабораторный."))
            }
            if !model.canPlayTests {
                notice(tr("Turn Timbre on", "Включите Timbre"), tr("The sweeps play through Timbre.", "Свипы играют через Timbre."))
            }
            Button(model.settings.room == nil ? tr("Measure", "Измерить") : tr("Measure again", "Измерить заново")) { runner.start() }
                .controlSize(.large)
                .disabled(!model.canPlayTests)
            if model.engineState == .waiting {
                Text(tr("Pause the music first.", "Поставьте музыку на паузу.")).font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
    }

    private var progressView: some View {
        VStack(alignment: .leading, spacing: 12) {
            let (text, value): (String, Double) = {
                switch runner.phase {
                case .noise: return (tr("Listening to the silence…", "Слушаю тишину…"), 0.1)
                case .sweep(let i): return (tr("Sweep \(i) of \(RoomCalibrationRunner.sweeps)…", "Свип \(i) из \(RoomCalibrationRunner.sweeps)…"), 0.1 + 0.8 * Double(i - 1) / Double(RoomCalibrationRunner.sweeps))
                default: return (tr("Working it out…", "Считаю…"), 0.95)
                }
            }()
            Text(text).font(.system(size: 14, weight: .semibold))
            ProgressView(value: value).frame(maxWidth: 380)
            Button(tr("Stop", "Прервать")) { runner.cancel() }.controlSize(.small)
        }
    }

    private func roomView(_ r: RoomCorrection, saved: Bool) -> some View {
        let fix = EQBank.response(bells: r.bells, sampleRate: 48000) + r.tiltCurve
        return VStack(alignment: .leading, spacing: 10) {
            Text(saved ? tr("Measured \(L10n.date(r.date, time: true))", "Замер от \(L10n.date(r.date, time: true))")
                       : tr("Result", "Результат")).sectionTitle()
            CurveChart(lines: [.init(curve: r.measured, color: .secondary, label: tr("What the microphone heard", "Что услышал микрофон")),
                               .init(curve: fix, color: Color.brand, label: tr("Timbre's correction", "Поправка Timbre"))],
                       range: 15)
                .frame(height: 160)
            HStack(spacing: 18) {
                fact(tr("Bass down to", "Бас до"), String(format: tr("~%.0f Hz", "~%.0f Гц"), r.lowLimitHz))
                fact(tr("Booming notes calmed", "Гул убран на нотах"), "\(r.bells.count)")
                fact(tr("Measurement", "Замер"), r.quality > 0.7 ? tr("clean", "чистый") : r.quality > 0.4 ? tr("fair", "средний") : tr("noisy", "шумный"))
            }
            if saved {
                HStack {
                    Toggle(tr("Use the correction", "Применять поправку"),
                           isOn: Binding(get: { model.settings.useRoom }, set: { v in model.updateSettings { $0.useRoom = v } }))
                        .toggleStyle(AppSwitch()).controlSize(.small)
                    Spacer()
                    Button(tr("Delete", "Удалить")) { model.setRoom(nil) }.controlSize(.small)
                }
            }
        }
    }

    private func fact(_ k: String, _ v: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(k).font(.system(size: 10.5)).foregroundStyle(.secondary)
            Text(v).font(.system(size: 13, weight: .semibold))
        }
    }

    private func bullet(_ s: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text("•").foregroundStyle(.secondary)
            Text(s).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
        }
    }
}
