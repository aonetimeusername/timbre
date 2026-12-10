<p align="center"><img src="docs/media/hero-en.jpg" alt="Timbre: a menu bar app that tunes your Mac's sound for the speakers or headphones in use" width="100%"></p>

# Timbre

**Your Mac's sound, tuned for what you're listening on.**

The same song needs different help on a laptop's speakers, in earbuds and on a speaker across the room. Timbre sits in the menu bar, takes everything your Mac plays and tunes it for the output in use. Connect headphones and the sound changes with them; there is no preset to pick. It also works out whether you're listening to music, a film, speech or a game. And there is a button you hold to hear the original at the same loudness, so you can judge the difference yourself.

**[Download Timbre](https://github.com/aonetimeusername/timbre/releases/latest/download/Timbre.dmg)** · macOS 14.2 or later · free, MIT · [Читать по-русски](README.ru.md)

## What you hear

Timbre remembers every output it has met and treats four kinds differently.

| Output | What changes |
|---|---|
| **Mac speakers** | The two speakers sit a hand apart, so stereo comes out narrow. Timbre widens it by cancelling part of what each speaker sends to the opposite ear; the timing comes from your MacBook's screen size. On the smaller MacBooks it also removes what the speakers can't play (below 60 Hz) and adds harmonics of those notes, so a bass line stays audible. The 14- and 16-inch MacBook Pro and the 15-inch MacBook Air have real woofers. There music gets more body around 110 Hz, a little less at 320 Hz, presence at 3 kHz and air above 10 kHz, plus harmonics of the notes that lie below the woofers. Films get a lighter version of the same. |
| **Headphones** | More weight around 120 Hz, where a kick drum has its body, a little less at 300 Hz and more air above 10 kHz. A wider image. And the Scene: whatever is panned wide in the mix gets six quiet early reflections, as from the walls of a small room. The Scene doesn't touch the centre: voice, kick and bass pass through it bit for bit in each ear. All of that is the sound for earbuds. Closed over-ear headphones play deep bass on their own, so for them (Headphone type: Over-ear in Settings → Sound) Timbre adds no weight at 120 Hz and holds the centre of the mix at the level it had. |
| **Wireless speaker** | A light touch. A small speaker already protects its own drivers, so Timbre doesn't cut or widen anything: it adds a little bass harmonics and keeps peaks 1.5 dB under full scale. If you measure the room (see below), it also takes down the bass notes your room exaggerates. |
| **Wired speakers / TV** | A slightly wider image and the corrections from the next table. Otherwise close to the original. |

On any output:

| | |
|---|---|
| **Quiet listening** | At low volume the ear loses bass and treble first. As you turn the Mac down, Timbre brings them back: up to 4 dB of bass on small speakers, up to 7 dB in headphones. |
| **The track** | Timbre compares the tonal balance of the song with how well-mastered music of that kind usually sounds and corrects it by at most 2.5 dB. A thin recording gets some body, a boomy one gets cleaned up. It moves slowly. |
| **Loud songs** | A boost needs headroom, and many modern masters have none. So Timbre plays up to 4 dB below the original (up to 6 dB on the larger MacBooks' own speakers) and raises the Mac's volume by the same amount; when Timbre stops, the volume goes back. Near full volume there is nothing left to raise, and with a loud master Timbre fades its own processing instead of squashing the song. A look-ahead limiter stands at the end of the chain. |
| **Hold: original** | Hold the button in the panel and you hear the unprocessed sound at the same loudness. Let go and Timbre is back. |

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/media/panel-headphones-en-dark.png">
    <img src="docs/media/panel-headphones-en-light.png" width="340" alt="The Timbre panel with headphones connected: the spectrum, seven modes, and what is applied right now">
  </picture>
</p>

## Modes

Auto is the default. A track playing in Spotify or Music means Music and a running game means Games; otherwise an on-device sound classifier tells music from speech and film sound. A new decision has to hold for three seconds before the sound changes, so it doesn't jump around inside a song. You can also pick a mode by hand.

| Mode | What it does |
|---|---|
| **Music** | The sound described above. |
| **Movies** | Dialogue forward (+2 dB around 2 kHz), a wider image, light compression. |
| **Voice** | For podcasts and lectures: cuts rumble below 90 Hz, lifts 3 kHz by 3 dB, turns widening and the Scene off. |
| **Games** | Lifts 3.5 kHz by 3 dB, trims the bass by 1.5 dB, widens. In headphones it uses crossfeed instead of the Scene. |
| **Night** | Heavy compression, so quiet and loud moments come closer together, 2 dB less bass, a little quieter overall. |
| **Pure** | No tuning at all. Only your hearing and room corrections stay. |

## Your ears and your room

Two optional measurements. Both stay on your Mac.

**Hearing test**, for headphones. Eight tones per ear from 250 Hz to 8 kHz; you hold a button while you hear the beeps and let go when they fade. It takes about five minutes. Timbre then lifts the tones you hear less, separately for each ear, by half of the difference and never by more than 9 dB. This is not a medical test.

**Room measurement**, for speakers and the Mac's own speakers. Timbre plays three four-second sweeps and listens with the Mac's built-in microphone; all of it takes about 25 seconds. Then it cuts the bass notes your room exaggerates with narrow filters. Above the bass it changes 2 dB at most, because a laptop microphone is not a lab microphone.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/media/settings-hearing-en-dark.png">
    <img src="docs/media/settings-hearing-en-light.png" width="720" alt="Settings, Hearing: the result of the test for each ear and the correction Timbre applies">
  </picture>
</p>

If you'd rather set the sound yourself, Settings → Sound has four knobs (Bass, Clarity, Space, Energy) and a ten-band equaliser. They are remembered per output and, if you want, per artist. The same page shows the curve Timbre is applying right now and the signal path: the spectrum as recorded, the spectrum after Timbre and, on a Bluetooth output, an estimate of what the link's compression changes.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/media/settings-sound-en-dark.png">
    <img src="docs/media/settings-sound-en-light.png" width="720" alt="Settings, Sound: the curve Timbre applies now, the signal path, the corrections and the Space slider">
  </picture>
</p>

## What it can't do

- It can't make a small speaker play notes it physically can't. Harmonics let you follow a bass line; they don't move air. A 13-inch laptop still has no sub-bass.
- It doesn't repair a recording. A harsh, clipped master stays harsh, and with no headroom left Timbre mostly gets out of the way.
- It can't repair Bluetooth. The link compresses the sound after Timbre has done its work, and while an app or dictation is using a headset's microphone the Mac sends that headset phone-quality sound. Settings → Sound shows an estimate of the first and says when the second is happening.
- It isn't surround. Timbre takes the Mac's stereo mix and gives stereo back. The Scene is a quiet sense of room, not speakers around your head.
- It can't tune one app and skip another. It is the whole Mac or nothing.
- It adds delay: about 12 ms at 48 kHz by its own count, which is shorter than one frame of 60 fps video. If you play an instrument through the Mac and monitor it live, turn Timbre off.

## Install

1. Download [Timbre.dmg](https://github.com/aonetimeusername/timbre/releases/latest/download/Timbre.dmg), open it and drag Timbre to Applications.
2. Open Timbre and click **Turn on Timbre** in the welcome window. Its icon appears in the menu bar.
3. macOS asks whether Timbre may record system audio. That permission is how an app gets the Mac's sound in order to process it. Click Allow, then play something.

If you clicked Don't Allow, go to System Settings → Privacy & Security → Screen & System Audio Recording → System Audio Recording Only and turn on Timbre. Until then the sound plays as is.

When you connect an output Timbre hasn't met, the panel asks what it is. It starts from a guess based on the device's name and, for a Bluetooth device, on whether it has a microphone. You can correct it.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/media/panel-new-output-en-dark.png">
    <img src="docs/media/panel-new-output-en-light.png" width="340" alt="The panel asking what a newly connected output is: Mac, headphones, speaker or wired speakers / TV">
  </picture>
</p>

To start Timbre with the Mac, turn on Settings → Smart → Open at login. When a new version is out, a line in the panel says so, and a click on it opens the download page. Timbre doesn't install anything by itself.

To remove it, quit Timbre with the power button in its panel and delete it from Applications. Its settings are in `~/Library/Application Support/Timbre` and `~/Library/Preferences/studio.nazaroff.timbre.plist`, its log in `~/Library/Logs/Timbre`.

## Does it work on my setup?

- **macOS 14.2 or later.** The system call Timbre uses to get the Mac's sound doesn't exist before that.
- **Tested on one Mac.** A 14-inch MacBook Pro with M3 Pro on macOS 27, with its own speakers and Apple's Bluetooth earbuds. The presets for smaller MacBooks, wireless speakers, wired speakers and TVs come from measurements and rules; nobody has listened to them on real hardware yet. The sound for closed over-ear headphones, new in 1.1, was tuned by measurement on a set of tracks and hasn't been confirmed by ear either. If something sounds wrong there, please open an issue.
- **Intel Macs.** The download is a universal build, but it has never been run on an Intel Mac.
- **Outputs it leaves alone.** Combined devices (aggregate and multi-output), virtual devices, and audio interfaces whose stereo pair isn't outputs 1 and 2. The panel says so and the sound plays as is.
- **One output.** Timbre plays everything on the Mac's current output. If an app sends its sound to a device you chose inside that app (a DJ tool cueing to headphones, for example), Timbre catches that too and plays it on the main output. For such setups, turn Timbre off.
- **Sample rate.** The Scene works at 44.1 and 48 kHz. At other rates headphones get everything except the Scene.
- **Calls.** While another app is using a microphone, Timbre steps aside and the sound plays as is, so the person you're talking to hears no echo. It comes back after the call. Siri and dictation don't count as calls.
- **Your volume.** With "Keep the volume" on, which is the default, Timbre raises the Mac's volume by up to 4 dB while it works and puts it back when it stops. If you'd rather it never touched the volume, turn that off in Settings → Sound.
- **Hearing test, room measurement, noise adaptation.** So far these have only been checked against simulated ears, rooms and noise. Treat the result as a starting point, and switch the correction off if it sounds worse.
- **Other audio tools.** We haven't tested Timbre next to other apps that process the Mac's sound, such as system-wide equalisers or virtual audio drivers. Run one at a time.

## Privacy

Timbre processes the sound in memory and sends it straight to your output. The sound is never recorded and never leaves the Mac. There is no account and no analytics.

It goes online for two things:

- **Update check.** Once a day it asks GitHub whether there is a newer release. GitHub sees that request the way any website sees a visit: your IP address, plus the word "Timbre" and its version number. The switch is in Settings → About, "Check for a new version once a day".
- **Genre lookup, off by default.** Spotify doesn't tell other apps a track's genre, and Music sometimes doesn't either. If you turn the lookup on in Settings → Smart, Timbre asks Apple's public iTunes catalogue and sends the artist's name, nothing else.

It uses the microphone for two things, and only when you ask:

- **Noise around you, off by default.** Timbre reads the loudness of the room from the Mac's built-in microphone. When the room is loud, it lifts the 2.5 kHz region by up to 3 dB and plays up to 3 dB louder. Only the level is used and no audio is kept. The orange microphone dot stays on in the menu bar for as long as this is enabled.
- **Room measurement.** About 25 seconds, when you press the button.

Timbre listens only through the Mac's built-in microphone, not through a headset's.

Timbre learns the current track from the notifications Spotify and Music broadcast on your Mac. It needs no login and has no access to your account. Timbre's settings on your Mac hold the artists you made your own tuning for and the last track that was playing, so that it can carry on after a restart. The log holds no track titles, device names or hearing results.

## How it works

macOS 14.2 added process taps to Core Audio: an app can ask for the mix of everything that plays and mute the original. Timbre opens a tap on everything except itself, runs the sound through a DSP chain written in C and writes the result to your output in 256-frame buffers. The tap starts unmuted. The Mac's own sound is switched off only after real samples have arrived, and a tap that brings nothing gives the sound back.

The chain has a high-pass, bass harmonics, a 31-band equaliser per channel, an exciter, the widener, a compressor, the Scene and a look-ahead limiter (1.5 ms). Above it sits the part that picks the settings from the output, the content, the volume and the track. The head responses the Scene needs are built on your Mac when Timbre starts, which takes about a third of a second.

The app's binary is also its test bench. `Timbre --selftest` runs the DSP and the decision logic without touching an audio device. Among other things it checks that the limiter never exceeds its ceiling, that with Timbre switched off the sound passes bit for bit, and that the Scene leaves the centre of the mix bit-exact in each ear. `Timbre --render in.mp3 out.wav` processes a file exactly as the live app would, so a change to the sound can be measured before anyone listens to it.

## Build it yourself

```
git clone https://github.com/aonetimeusername/timbre.git
cd timbre
tools/build.sh --check
```

That builds `build/Timbre.app` for your Mac and runs the self-test. There is no Xcode project; the scripts call `clang` and `swiftc` directly. We build with Xcode 27.1. More in [CONTRIBUTING.md](CONTRIBUTING.md).

## License

MIT, © 2026 [NAZAROFF.STUDIO](https://nazaroff.studio). See [LICENSE](LICENSE). We also make [Thrum](https://github.com/aonetimeusername/thrum), haptic feedback for the Mac's trackpad, and [Uncork](https://uncorkmac.com/?src=timbre-github), a free app that runs Windows games from your Steam library on Apple Silicon Macs.
