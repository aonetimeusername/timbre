#!/usr/bin/env python3
"""What a sound does to the centre and the sides in absolute dB, track by track (out minus in).

  tools/absolute.py                                  # headphones at -10 dB, earbuds against over-ear
  tools/absolute.py --volume -14 --only 6
  tools/absolute.py --a "--fit overEar" --b "--over-ear width=0.5"    # any two sets of render options
  tools/absolute.py --kind laptop --a "" --b "--voicing off"

survey.py shows tone relative to 1 kHz, so a centre that drops as a whole stays hidden there. This prints the render
report's own "bands" row (the mid, L+R) with the room the auto level made added back, as the volume make-up does
in the app, plus the side at 1 kHz, the trim, the room, the limiter and the loudness change.
Tracks: Local/listen.txt. Binary: build/Timbre.app (--bin for another).
"""
import argparse, concurrent.futures as cf, os, re, subprocess, sys, tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BANDS = ["31", "63", "125", "250", "500", "1k", "2k", "4k", "8k", "16k"]


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--kind", default="headphones")
    ap.add_argument("--volume", type=float, default=-10)
    ap.add_argument("--a", default="", help="render options of the first sound (default: none, the earbud sound)")
    ap.add_argument("--b", default="--fit overEar", help="render options of the second sound")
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
    tmp = tempfile.mkdtemp(prefix="timbre-abs-")

    def run(job):
        i, tag, extra = job
        cmd = [a.bin, "--render", songs[i], f"{tmp}/{i}{tag}.wav", "--kind", a.kind, "--volume-db", str(a.volume), "--adaptive",
               "--start", str(a.start), "--seconds", str(a.seconds)] + extra.split()
        out = subprocess.run(cmd, capture_output=True, text=True)
        rep = out.stdout + out.stderr
        def row(name):
            m = re.search(rf"^{name}\s+(.*)$", rep, re.M)
            return dict(zip(*[iter(m.group(1).split())] * 2)) if m else None
        pk = re.search(r"limiter max ([-\d.]+) dB.*auto-level trim ([-+\d.]+) dB.*room made ([\d.]+) dB", rep)
        lu = re.search(r"BS.1770: [-\d.]+ -> [-\d.]+ \(([-+\d.]+) LU\)", rep)
        if not (row("bands") and row("side") and pk and lu):
            sys.exit(f"render failed: {' '.join(cmd)}\n{rep[-600:]}")
        os.remove(f"{tmp}/{i}{tag}.wav")
        return (i, tag), (row("bands"), row("side"), float(pk.group(1)), float(pk.group(2)), float(pk.group(3)), float(lu.group(1)))

    jobs = [(i, tag, extra) for i in range(len(songs)) for tag, extra in (("A", a.a), ("B", a.b))]
    with cf.ThreadPoolExecutor(a.j) as ex:
        res = dict(ex.map(run, jobs))
    os.rmdir(tmp)
    print(f"{a.kind} at {a.volume:g} dB, out - in in dB with the room given back.  A: {a.a or '(as installed)'}   B: {a.b}")
    print(f"{'track':22}   {'trim':>5} {'room':>4} {'lim':>5} {'LU':>5} | " + " ".join(f"{b:>5}" for b in BANDS) + " | side1k")
    worst = {"A": [0.0, 0.0], "B": [0.0, 0.0]}
    for i, s in enumerate(songs):
        for tag in "AB":
            bands, side, lim, trim, room, lu = res[(i, tag)]
            v = {b: float(bands[b]) + room for b in BANDS}
            worst[tag][0] = min(worst[tag][0], min(v[b] for b in ("31", "63", "125")))
            worst[tag][1] = min(worst[tag][1], min(v[b] for b in ("500", "1k", "2k", "4k")))
            name = os.path.basename(s)[:22] if tag == "A" else ""
            print(f"{name:22} {tag} {trim:+5.1f} {room:4.1f} {lim:5.1f} {lu + room:+5.1f} | " + " ".join(f"{v[b]:+5.1f}" for b in BANDS)
                  + f" | {float(side['1k']) + room:+5.1f}")
    for tag in "AB":
        print(f"{tag}: lowest bass band {worst[tag][0]:+.1f} dB, lowest 500 Hz-4 kHz band {worst[tag][1]:+.1f} dB over {len(songs)} tracks")


if __name__ == "__main__":
    main()
