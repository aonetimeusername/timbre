import AppKit
import SwiftUI

/// Runs the hearing test: one tone at a time, the person holds the button (or Space) while they hear it.
final class HearingTestRunner: ObservableObject {
    enum Phase: Equatable { case ready, running, gap, interrupted(String), finished }
    @Published private(set) var phase: Phase = .ready
    @Published private(set) var stepIndex = 0
    @Published var pressed = false
    @Published private(set) var progress = 0.0
    @Published private(set) var result: HearingProfile?

    private let model: AppModel
    private let steps = HearingPlan.steps
    private var tracker = BekesyTracker()
    private var thresholds: [HearingPlan.Step: Double] = [:]
    private var timer: Timer?
    private var last = Date()
    private var gapLeft = 0.0
    private var startVolume: Double?
    private var keyMonitor: Any?
    private var startDevice = ""

    init(model: AppModel) { self.model = model }

    /// Whatever happens to the view (another section, the window closed), the Mac never stays muted with a beep on.
    deinit {
        timer?.invalidate()
        if let m = keyMonitor { NSEvent.removeMonitor(m) }
        if phase == .running || phase == .gap {
            let model = self.model
            DispatchQueue.main.async { model.endTest() }
            Log.write("hearing test: abandoned, test signals off")
        }
    }

    var isRunning: Bool { phase == .running || phase == .gap }

    /// Snapshots only: a test in progress.
    func demoRunning(step: Int, pressed: Bool) {
        stepIndex = step
        self.pressed = pressed
        phase = .running
        progress = (Double(step) + 0.4) / Double(steps.count)
    }

    var step: HearingPlan.Step { steps[min(stepIndex, steps.count - 1)] }

    func start() {
        thresholds = [:]
        stepIndex = 0
        result = nil
        startVolume = model.engine.volumeDb
        startDevice = model.deviceKey
        model.beginTest()
        tracker = BekesyTracker()
        phase = .gap
        gapLeft = 1.2
        last = Date()
        installKeys()
        let t = Timer(timeInterval: 0.02, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        Log.write("hearing test: started at volume \(startVolume.map { String(format: "%.1f dB", $0) } ?? "unknown")")
    }

    func cancel() {
        if isRunning { stop() }
        phase = .ready
    }

    private func stop() {
        timer?.invalidate()
        timer = nil
        if let m = keyMonitor { NSEvent.removeMonitor(m) }
        keyMonitor = nil
        model.endTest()
    }

    private func installKeys() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] e in
            guard let self, e.keyCode == 49 else { return e }      // space
            self.pressed = e.type == .keyDown
            return nil
        }
    }

    private func tick() {
        let now = Date()
        let dt = min(now.timeIntervalSince(last), 0.1)
        last = now
        if let v0 = startVolume, let v = model.engine.volumeDb, abs(v - v0) > 1 {
            Log.write("hearing test: volume changed \(v0) -> \(v), stopped")
            stop()
            phase = .interrupted(tr("The volume changed. The test compares tones at one volume: set it back and start again.",
                                    "Громкость изменилась. Тест сравнивает тоны на одной громкости: верните её и начните заново."))
            return
        }
        if model.deviceKey != startDevice || !model.canPlayTests {
            Log.write("hearing test: output changed or sound engine stopped, stopped")
            stop()
            phase = .interrupted(tr("The headphones changed or Timbre stopped. Start again.", "Наушники сменились или Timbre остановился. Начните заново."))
            return
        }
        switch phase {
        case .gap:
            model.setTone(freq: step.freq, levelDb: -120, ears: step.ear == 0 ? 1 : 2, on: false)
            gapLeft -= dt
            if gapLeft <= 0 { tracker = BekesyTracker(); phase = .running }
        case .running:
            tracker.step(pressed: pressed, dt: dt)
            model.setTone(freq: step.freq, levelDb: tracker.level, ears: step.ear == 0 ? 1 : 2, on: true)
            if tracker.finished {
                thresholds[step] = tracker.threshold ?? tracker.ceilingDb
                Log.write(String(format: "hearing test: step %d of %d done", stepIndex + 1, steps.count))
                if stepIndex + 1 >= steps.count {
                    finish()
                    return
                }
                stepIndex += 1
                phase = .gap
                gapLeft = 1.0
            }
        default:
            break
        }
        progress = (Double(stepIndex) + min(tracker.elapsed / 25, 0.95)) / Double(steps.count)
    }

    private func finish() {
        stop()
        // a tone left unanswered ends at the loudest level: with fewer than half the tones heard there is nothing
        // to compare (volume too low, no answers at all), so no result rather than a made-up hearing loss
        let ceiling = BekesyTracker().ceilingDb
        let heard = thresholds.values.filter { $0 < ceiling - 0.5 }.count
        result = heard * 2 >= max(thresholds.count, 1)
            ? HearingPlan.profile(thresholds: thresholds, deviceName: model.device?.name ?? "") : nil
        phase = .finished
        progress = 1
    }

    func save() {
        if let r = result { model.setHearing(r) }
        phase = .ready
    }
}

struct HearingSettings: View {
    @ObservedObject var model: AppModel
    @StateObject private var runner: HearingTestRunner

    init(model: AppModel, runner: HearingTestRunner? = nil) {
        self.model = model
        _runner = StateObject(wrappedValue: runner ?? HearingTestRunner(model: model))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            switch runner.phase {
            case .ready:
                intro
                if let h = model.hearing { profileView(h) }
            case .running, .gap:
                testView
            case .interrupted(let why):
                notice(tr("The test stopped", "Тест остановлен"), why)
                Button(tr("Back", "Назад")) { runner.cancel() }
            case .finished:
                if let r = runner.result {
                    Text(tr("Done. This is how your ears compare with typical hearing:", "Готово. Так ваши уши отличаются от обычного слуха:"))
                        .font(.system(size: 12.5))
                    audiogram(r)
                    HStack {
                        Button(tr("Use it", "Применить")) { runner.save() }.keyboardShortcut(.defaultAction)
                        Button(tr("Discard", "Не сохранять")) { runner.cancel() }
                    }
                } else {
                    notice(tr("Not enough answers", "Не хватило ответов"), tr("Try again in a quiet place.", "Попробуйте ещё раз в тишине."))
                }
            }
        }
        .onDisappear { if runner.isRunning { runner.cancel() } }
    }

    private var isHeadphones: Bool { model.settings.kind == .headphones }

    private var intro: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(tr("Everyone hears a little differently, and every pair of headphones sounds different in your ears. A short test (about 5 minutes) finds which tones you hear less, on each ear, and Timbre gently lifts them in headphones.",
                    "Все слышат немного по-разному, и любые наушники звучат в ваших ушах по-своему. Короткий тест (около 5 минут) найдёт, какие тона вы слышите хуже, отдельно на каждое ухо, и Timbre мягко поднимет их в наушниках."))
                .font(.system(size: 12.5)).fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 5) {
                bullet(tr("Put on your headphones and sit somewhere quiet.", "Наденьте наушники и сядьте в тишине."))
                bullet(tr("Set the volume you usually listen at, and don't change it during the test.", "Поставьте громкость, на которой обычно слушаете, и не меняйте её во время теста."))
                bullet(tr("You'll hear beeps. Hold the button (or Space) while you hear them, let go when they're gone.",
                          "Будут звучать гудки. Держите кнопку (или пробел), пока их слышите, и отпускайте, когда пропали."))
                bullet(tr("This is not a medical test.", "Это не медицинский тест."))
            }
            if !isHeadphones {
                notice(tr("Connect headphones", "Подключите наушники"),
                       tr("The test runs in headphones. The current output is \(model.device?.name ?? "—") (\(model.settings.kind.title.lowercased())).",
                          "Тест проходит в наушниках. Сейчас звук идёт в \(model.device?.name ?? "—") (\(model.settings.kind.title.lowercased()))."))
            } else if !model.canPlayTests {
                notice(tr("Turn Timbre on", "Включите Timbre"), tr("The test plays its tones through Timbre.", "Тест играет тоны через Timbre."))
            }
            Button(model.hearing == nil ? tr("Start the test", "Начать тест") : tr("Take the test again", "Пройти заново")) { runner.start() }
                .controlSize(.large)
                .disabled(!isHeadphones || !model.canPlayTests)
            if model.engineState == .waiting {
                Text(tr("Pause the music first.", "Поставьте музыку на паузу.")).font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
    }

    private var testView: some View {
        VStack(alignment: .leading, spacing: 16) {
            ProgressView(value: runner.progress)
            HStack(spacing: 10) {
                Image(systemName: "ear").font(.system(size: 26)).scaleEffect(x: runner.step.ear == 0 ? -1 : 1, y: 1)
                    .foregroundStyle(Color.brand)
                VStack(alignment: .leading, spacing: 2) {
                    Text(runner.step.ear == 0 ? tr("Left ear", "Левое ухо") : tr("Right ear", "Правое ухо")).font(.system(size: 15, weight: .semibold))
                    Text(tr("Tone \(runner.stepIndex % HearingPlan.freqs.count + 1) of \(HearingPlan.freqs.count)",
                            "Тон \(runner.stepIndex % HearingPlan.freqs.count + 1) из \(HearingPlan.freqs.count)"))
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                }
            }
            HoldButton(pressed: $runner.pressed, prominent: true) {
                VStack(spacing: 4) {
                    Image(systemName: runner.pressed ? "waveform" : "hand.point.up.left").font(.system(size: 22))
                    Text(runner.pressed ? tr("I hear it", "Слышу") : tr("Hold while you hear the beeps", "Держите, пока слышите гудки"))
                        .font(.system(size: 13, weight: .medium))
                }
                .padding(.vertical, 18)
            }
            .frame(maxWidth: 380)
            HStack {
                Text(tr("Space works too.", "Можно держать пробел.")).font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
                Button(tr("Stop", "Прервать")) { runner.cancel() }.controlSize(.small)
            }
            .frame(maxWidth: 380)
        }
    }

    private func profileView(_ h: HearingProfile) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(tr("Your result from \(L10n.date(h.date))", "Ваш результат от \(L10n.date(h.date))")).sectionTitle()
            audiogram(h)
            HStack {
                Text(tr("Strength", "Сила поправки")).font(.system(size: 12))
                Slider(value: Binding(get: { h.strength }, set: { v in var x = h; x.strength = v; model.setHearing(x) }), in: 0...1)
                    .frame(width: 200)
                    .controlSize(.small)
                Text("\(Int(h.strength * 100)) %").font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
                Spacer()
                Button(tr("Delete", "Удалить")) { model.setHearing(nil) }.controlSize(.small)
            }
        }
    }

    /// Hearing relative to typical, as the compensation curve Timbre applies (up = lifted).
    private func audiogram(_ h: HearingProfile) -> some View {
        let c = h.compensation()
        return VStack(alignment: .leading, spacing: 4) {
            CurveChart(lines: [.init(curve: c.left, color: Color.brand, label: tr("Left ear: lift", "Левое ухо: подъём")),
                               .init(curve: c.right, color: .orange, label: tr("Right ear: lift", "Правое ухо: подъём"))],
                       range: 9)
                .frame(height: 150)
            Text(tr("Flat line: you hear that tone like most people. Up: Timbre lifts it for you (half of the difference, at most 9 dB).",
                    "Ровная линия: этот тон вы слышите как большинство. Вверх: Timbre поднимает его для вас (на половину разницы, не больше 9 дБ)."))
                .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func bullet(_ s: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text("•").foregroundStyle(.secondary)
            Text(s).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
        }
    }
}

func notice(_ title: String, _ text: String) -> some View {
    HStack(alignment: .top, spacing: 10) {
        Image(systemName: "info.circle").foregroundStyle(.orange).font(.system(size: 15))
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: 12, weight: .semibold))
            Text(text).font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
    .padding(10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.08)))
}
