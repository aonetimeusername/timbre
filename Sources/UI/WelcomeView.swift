import SwiftUI

/// First launch: what Timbre does, one switch for the microphone feature, one button.
struct WelcomeContent: View {
    @ObservedObject var model: AppModel
    var compact = false
    var onDone: () -> Void = {}
    @State private var noise = false

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 10 : 14) {
            if !compact {
                HStack(spacing: 12) {
                    AppGlyph(size: 52)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Timbre").font(.system(size: 22, weight: .bold))
                        Text(tr("Smart sound for your Mac", "Умный звук для Mac")).foregroundStyle(.secondary)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 9) {
                point("dial.medium", tr("Tunes the sound your Mac plays", "Настраивает звук, который играет Mac"),
                      tr("Spotify, YouTube, games, films: fuller bass on small speakers, clearer voices, wider stereo.",
                         "Spotify, YouTube, игры, кино: плотнее бас на маленьких динамиках, чётче голоса, шире стерео."))
                point("sparkles", tr("Listens and adapts", "Слушает и подстраивается"),
                      tr("Recognises music, speech, films and games, follows the track and keeps loud songs from distorting.",
                         "Узнаёт музыку, речь, кино и игры, подстраивается под трек и не даёт громким песням хрипеть."))
                point("headphones", tr("Your headphones, your ears, your room", "Под ваши наушники, уши и комнату"),
                      tr("A short hearing test for headphones and a microphone measurement for speakers.",
                         "Короткая проверка слуха в наушниках и замер колонок микрофоном."))
            }
            Toggle(isOn: $noise) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(tr("Adapt to noise around me", "Подстраиваться под шум вокруг")).font(.system(size: 12))
                    Text(tr("Uses the built-in microphone, only its level, nothing is recorded. Can be changed later.",
                            "Через встроенный микрофон, только уровень, ничего не записывается. Можно поменять потом."))
                        .font(.system(size: 10.5)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .toggleStyle(AppSwitch())
            .controlSize(.small)
            Button {
                model.finishWelcome(noiseAdaptation: noise)
                onDone()
            } label: {
                Text(tr("Turn on Timbre", "Включить Timbre")).frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
            Text(tr("macOS will ask to allow system audio recording: that is how Timbre gets the sound to process. The sound is never recorded or sent anywhere.",
                    "macOS спросит разрешение на запись системного звука: так Timbre получает звук для обработки. Звук не записывается и никуда не отправляется."))
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func point(_ symbol: String, _ title: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 15))
                .foregroundStyle(Color.brand)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 12.5, weight: .semibold))
                Text(text).font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct WelcomeWindowView: View {
    @ObservedObject var model: AppModel
    var close: () -> Void = {}
    var body: some View {
        WelcomeContent(model: model, compact: false, onDone: close)
            .padding(24)
            .frame(width: 420)
            .tint(Color.brand)
    }
}
