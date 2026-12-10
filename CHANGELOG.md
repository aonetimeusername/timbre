# Changelog

## 1.1.0 (10 December 2026)

- The 14- and 16-inch MacBook Pro and the 15-inch MacBook Air get a sound of their own in music and films: more body around 110 Hz, presence at 3 kHz, air above 10 kHz and more harmonics of the notes below the woofers. In 1.0 only the wider image could be heard there.
- Closed over-ear headphones get a sound of their own. Choose Earbuds or Over-ear under the output's kind in Settings → Sound; for a new output Timbre guesses from the name. Over-ear adds no bass weight and holds the centre of the mix at the level it had. It was tuned by measurement and hasn't been confirmed by ear yet.
- Settings → Sound shows the signal path: the spectrum as recorded, after Timbre and, on Bluetooth, an estimate of what the link's compression changes. It also says when a headset has dropped to phone quality because something is using its microphone. The spectrum in the panel has a legend.
- Fixed: the automatic level could creep up during silence, and the next loud song started squashed by the limiter.
- Fixed: a renamed Bluetooth headset could be taken for a speaker. Timbre now tells a headset by its microphone.

## 1.0.0 (9 December 2026)

First public release.

- Tunes everything the Mac plays for the output in use: the Mac's own speakers (wider stereo, and on the smaller MacBooks a bass line you can hear), headphones (more weight in the bass, more air, a wider image and the Scene), wireless speakers (a light touch) and wired speakers or a TV.
- Auto mode picks Music, Movies, Voice or Games from what is playing; Night and Pure are there to pick by hand.
- Loudness compensation at low volume, a slow correction of each track's tonal balance (at most 2.5 dB), and room for loud masters: Timbre plays up to 4 dB below the original and raises the Mac's volume by the same, then gives it back.
- "Hold: original" plays the unprocessed sound at the same loudness for as long as you hold it.
- A hearing test for headphones and a room measurement for speakers, both optional.
- Steps aside during calls. A new version is announced in the panel after a daily check on GitHub, which can be turned off in Settings → About.
