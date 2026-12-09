# Working on Timbre

## Build and check in a minute

```
tools/build.sh --check   # build/Timbre.app for this Mac + self-test
tools/build.sh --run     # build and (re)start it in the background
```

No Xcode project: `tools/common.sh` compiles `Core/*.c` with clang and everything in `Sources/` with `swiftc`. Strings sit next to each other in the code as `tr("English", "Русский")`, so a change never forgets the other language.

## Command line

The app binary is also the test bench. Nothing below shows a window or a menu bar icon, and nothing touches the system output except `--smoke`, `--probe plumbing` and `--spatial-demo`.

```
B=build/Timbre.app/Contents/MacOS/Timbre
$B --selftest                                  # DSP, composer, volume make-up on fake devices, hearing test
$B --render song.mp3 out.wav --kind headphones --volume-db -14 --mode music
$B --render song.mp3 out.wav --kind laptop --adaptive --curve   # also print the EQ curve and DSP settings
$B --render song.mp3 out.wav --ab --start 45                    # blind A/B pair at equal loudness
$B --snapshot shots/                           # every UI state as PNG, light and dark (TIMBRE_LANG=ru)
$B --probe devices                             # what Core Audio says about each output
$B --help                                      # all of it
```

`--render` runs a file through the same composer and DSP as the live app, so a change to the sound can be measured before anyone listens to it. For many tracks at once:

```
tools/survey.py --tracks my-tracks.txt                 # one table: loudness, limiter, octave bands, each ear
tools/survey.py --tracks my-tracks.txt --vs scene=0    # how big a change is, and where
tools/measure.sh --kind speaker --size medium          # compact before/after blocks
```

The track list is a text file with one path per line.

## Where things are

| File | What |
|---|---|
| `Core/tb_dsp.c` | the DSP: EQ, bass harmonics, width, scene, compressor, look-ahead limiter |
| `Core/tb_host.c` | the real-time IOProc: tap in, DSP, device out |
| `Sources/Audio/AudioEngine.swift` | process tap, private aggregate device, mute switching, calls, device changes |
| `Sources/Audio/VolumeMakeup.swift` | raising the device volume by the reserve and giving it back |
| `Sources/Audio/HRIR.swift` | the head responses the scene uses, measured on this Mac at start-up |
| `Sources/Smart/Composer.swift` | from device, content, volume and track to one set of DSP parameters |
| `Sources/Smart/Loudness.swift`, `Analyzer.swift` | the auto level and the content classifier |
| `Sources/Smart/HearingTest.swift`, `RoomMath.swift` | the hearing test and the room measurement |
| `Sources/Smart/NowPlaying.swift` | Spotify and Music notifications |
| `Sources/UI/` | menu bar panel, settings, welcome window, snapshots |

## Rules the code keeps

- The Mac must never go silent because of Timbre. The tap starts unmuted and mutes the original only once real samples arrive; a tap that brings nothing gives the Mac its sound back.
- The listener's volume is theirs. A volume key press is never fought; whatever Timbre raised is given back on stop, quit, device change, unplug (when the device returns) and after a crash (at the next launch).
- Laptop speakers keep their sound bit for bit unless a change is meant for them: `--render` before and after, then compare the files.

## Releases

`tools/release.sh` builds a universal app with the hardened runtime, notarizes and staples it, builds the disk image with `dmgbuild`, and notarizes and staples that too. Output goes to `dist/`. It needs a Developer ID Application certificate and a notarytool keychain profile:

```
python3 -m venv tools/.venv && tools/.venv/bin/pip install dmgbuild
NOTARY_PROFILE=<your profile> tools/release.sh
```

The version lives in `VERSION`. The release asset must keep the name `Timbre.dmg`, because the download links point to `releases/latest/download/Timbre.dmg`.
