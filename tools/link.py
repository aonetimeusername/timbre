#!/usr/bin/env python3
"""What the Bluetooth link's compression does to each track, as recorded and after Timbre.

  tools/link.py                                   # 14 tracks, AAC-LC 256 and 192 kbps, source against the over-ear sound
  tools/link.py --only 4 --kbps 256
  tools/link.py --sound "" --aac eld              # the earbud sound, the low-delay AAC that AirPods get
  tools/link.py --kind laptop --sound ""          # any render options in --sound

Each excerpt goes through Apple's AAC encoder and back (Timbre --link). Printed: how far below the music the
difference sits, centre / sides, in dB (bigger is cleaner), and the level kept at 16 and 20 kHz. It is an estimate
of the link: what the Mac really agreed with the headset is only in the system's Bluetooth log.
Tracks: Local/listen.txt. Binary: build/Timbre.app (--bin for another).
"""
import argparse, concurrent.futures as cf, os, re, subprocess, sys, tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--kind", default="headphones")
    ap.add_argument("--volume", type=float, default=-10)
    ap.add_argument("--sound", default="--fit overEar", help="render options of Timbre's sound (default: over-ear headphones)")
    ap.add_argument("--kbps", default="256,192")
    ap.add_argument("--aac", default="lc", choices=["lc", "eld"])
    ap.add_argument("--only", type=int, default=0, help="first N tracks")
    ap.add_argument("--start", type=float, default=25)
    ap.add_argument("--seconds", type=float, default=60)
    ap.add_argument("--bin", default=f"{ROOT}/build/Timbre.app/Contents/MacOS/Timbre")
    ap.add_argument("-j", type=int, default=6)
    a = ap.parse_args()
    listing = f"{ROOT}/Local/listen.txt"
    if not os.path.exists(listing):
        sys.exit(f"no track list: {listing}")
    songs = [os.path.expanduser(l.strip()) for l in open(listing) if l.strip() and not l.startswith("#")]
    songs = [s for s in songs if os.path.exists(s)]
    if a.only: songs = songs[:a.only]
    if not songs:
        sys.exit(f"none of the tracks in {listing} exist")
    rates = [int(k) for k in a.kbps.split(",")]
    tmp = tempfile.mkdtemp(prefix="timbre-link-")

    def link(path, kbps, excerpt):
        cmd = [a.bin, "--link", path, "--kbps", str(kbps), "--aac", a.aac] + (["--start", str(a.start), "--seconds", str(a.seconds)] if excerpt else [])
        rep = subprocess.run(cmd, capture_output=True, text=True).stdout
        tot = re.search(r"sits ([-\d.]+) dB below the music in the centre, ([-\d.]+) dB", rep)
        kept = re.search(r"^kept\s+(.*)$", rep, re.M)
        if not (tot and kept):
            sys.exit(f"link failed: {' '.join(cmd)}\n{rep[-400:]}")
        k = dict(zip(*[iter(kept.group(1).split())] * 2))
        pk = re.search(r"^peaks\s+source ([-+\d.]+) dBFS .*? decoded ([-+\d.]+) dBFS .*? decoded \d+ samples in ([\d.]+) %", rep, re.M)
        if not pk:
            sys.exit(f"no peaks row (an older binary? tools/build.sh): {' '.join(cmd)}")
        return float(tot.group(1)), float(tot.group(2)), float(k["16k"]), float(k["20k"]), float(pk.group(1)), float(pk.group(2)), float(pk.group(3))

    def run(i):
        wav = f"{tmp}/{i}.wav"
        cmd = [a.bin, "--render", songs[i], wav, "--kind", a.kind, "--volume-db", str(a.volume), "--adaptive",
               "--start", str(a.start), "--seconds", str(a.seconds)] + a.sound.split()
        out = subprocess.run(cmd, capture_output=True, text=True)
        if not os.path.exists(wav):
            sys.exit(f"render failed: {' '.join(cmd)}\n{(out.stdout + out.stderr)[-400:]}")
        res = {(tag, k): link(path, k, excerpt) for k in rates for tag, path, excerpt in (("src", songs[i], True), ("on", wav, False))}
        os.remove(wav)
        return i, res

    with cf.ThreadPoolExecutor(a.j) as ex:
        res = dict(ex.map(run, range(len(songs))))
    os.rmdir(tmp)
    print(f"AAC-{a.aac.upper()}: dB the difference sits below the music, centre/sides (bigger is cleaner); "
          f"'on' is {a.kind} at {a.volume:g} dB {a.sound or '(as installed)'}")
    print(f"{'track':24}" + "".join(f" | {k:>3} recorded   with Timbre   16k   20k" for k in rates))
    worst = {(tag, k): [99.0, 99.0] for k in rates for tag in ("src", "on")}
    for i, s in enumerate(songs):
        line = f"{os.path.basename(s)[:24]:24}"
        for k in rates:
            (sm, ss, *_), (om, os_, k16, k20, *_) = res[i][("src", k)], res[i][("on", k)]
            for tag, m, sd in (("src", sm, ss), ("on", om, os_)):
                worst[(tag, k)] = [min(worst[(tag, k)][0], m), min(worst[(tag, k)][1], sd)]
            line += f" |     {sm:4.1f}/{ss:4.1f}    {om:4.1f}/{os_:4.1f}  {k16:+5.1f} {k20:+5.1f}"
        print(line)
    for k in rates:
        w, v = worst[("src", k)], worst[("on", k)]
        print(f"{k} kbps, the least clean track: recorded {w[0]:.1f}/{w[1]:.1f} dB, with Timbre {v[0]:.1f}/{v[1]:.1f} dB")
    # A lossy codec gives back higher peaks than it was given; a headset that decodes in fixed point clips what
    # stands above full scale at any listening volume (Bluetooth volume is set in the headset, after the decoder).
    print("\npeaks, dBFS: into the codec -> out of it, and the share of 10 ms windows with samples above full scale")
    print(f"{'track':24}" + "".join(f" | {k:>3} recorded              with Timbre" for k in rates))
    over = {(tag, k): 0 for k in rates for tag in ("src", "on")}
    for i, s in enumerate(songs):
        line = f"{os.path.basename(s)[:24]:24}"
        for k in rates:
            for tag in ("src", "on"):
                *_, pin, pout, share = res[i][(tag, k)]
                over[(tag, k)] += share >= 1
                line += f"{' |    ' if tag == 'src' else '  '}{pin:+5.1f} -> {pout:+5.1f} {share:5.1f} %"
        print(line)
    for k in rates:
        print(f"{k} kbps, tracks above full scale in 1 % of windows or more: recorded {over[('src', k)]}, with Timbre {over[('on', k)]} of {len(songs)}")


if __name__ == "__main__":
    main()
