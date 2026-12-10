#!/usr/bin/env python3
"""What Timbre does to a whole set of tracks, in one table (renders exactly like the live app, in parallel).

  tools/survey.py                         # installed sound, headphones at -14 dB, Local/listen.txt
  tools/survey.py --set width=2,scene=0   # a variant (render --set keys: Timbre --help)
  tools/survey.py --vs scene=0            # two variants: per track how big the difference is and where it is
  tools/survey.py --kind laptop --volume -24 --only 6 --start 60
  tools/survey.py --preroll 0 --only 3    # the first seconds after switching on (limall: the whole render)
  tools/survey.py --bin /path/to/old/Timbre --kind laptop   # an older build, e.g. to prove a path unchanged
  tools/survey.py --tsv ...               # tab-separated, for scripts (the table's columns shift with Cyrillic)
  tools/survey.py --fixed                 # the preset alone: no per-track tone tuning
  tools/survey.py --args "--strength 1"   # a fixed dose instead of Timbre's own (or --space 0.6, --bass 0.5, ...)
  tools/survey.py --kind laptop --volume -11 --vs "" --vs-args "--voicing off"   # the built-in speakers' sound against
                                          # the one without it (--vs-args: options for the reference side only)

Columns (all out against in, tone relative to 1 kHz so a level change does not show as tone):
  LU    loudness change (BS.1770); the live app gives level back through the device volume
  lim   limiter in the settled last third: deepest dB / share of time over 1.5 dB
  63 125 250 4k 8k 16k   tone of the mid (L+R) by octave, dB relative to the 1 kHz octave
  side  side/mid change, dB (how much wider)
  flags LIM limiter busy, BASS+ / HARSH / DULL tone outliers, WIDE+ more than +5 dB of side,
        FADE enhancement turned down for lack of headroom, QUIET level loss the volume make-up does not give back
With --vs: diff = loudness of (A - B) under the output, LU (how loud the change itself is; -40 = nothing),
ear = the largest change in either ear by octave (63 Hz..16 kHz) after one level factor for the pair, dB
(colouration; keep under 0.5 for anything meant to be clean), then the per-column change B - A.
Renders start 15 s before the excerpt (as in the app, the auto level has settled).
"""
import argparse, concurrent.futures as cf, os, re, subprocess, sys, tempfile, shutil

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BIN = os.path.join(ROOT, "build/Timbre.app/Contents/MacOS/Timbre")
COLS = ["63", "125", "250", "4k", "8k", "16k"]


def tracks(path, only):
    if not os.path.exists(path):
        sys.exit(f"no track list: {path} (one path per line, # comments)")
    out = []
    for line in open(path, encoding="utf-8"):
        line = line.strip()
        if line and not line.startswith("#"):
            p = os.path.expanduser(line)
            if not os.path.exists(p):
                print(f"missing, skipped: {p}", file=sys.stderr)
                continue
            out.append(p)
    return out[:only] if only else out


def render(song, wav, a, sets, extra=""):
    cmd = [a.bin or BIN, "--render", song, wav, "--kind", a.kind] + ([] if a.fixed else ["--adaptive"]) + ["--start", str(a.start),
           "--seconds", str(a.seconds), "--volume-db", str(a.volume), "--preroll", str(a.preroll), "--curve"]
    if sets:
        cmd += ["--set", sets]
    cmd += a.args.split() + extra.split()
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError(f"render failed for {os.path.basename(song)}:\n{r.stdout}{r.stderr}")
    return parse(r.stdout)


def parse(rep):
    m = {}
    if (x := re.search(r"BS\.1770: (\S+) -> (\S+) \(([-+\d.]+) LU\)", rep)):
        m["in"], m["out"], m["LU"] = float(x[1]), float(x[2]), float(x[3])
    if (x := re.search(r"auto-level trim ([-+\d.]+) dB", rep)):
        m["trim"] = float(x[1])
    if (x := re.search(r"boosts x([\d.]+), room made ([\d.]+) dB", rep)):
        m["boosts"], m["room"] = float(x[1]), float(x[2])
    if (x := re.search(r"limiter max ([-\d.]+) dB, >3 dB in (\d+)% of time", rep)):
        m["limall"], m["limallpct"] = float(x[1]), int(x[2])      # the whole render, start included
    if (x := re.search(r"settled\s+last third: limiter max ([-\d.]+) dB, >1\.5 dB in (\d+)% of time", rep)):
        m["limdb"], m["limpct"] = float(x[1]), int(x[2])
    if (x := re.search(r"^bands\s+(.*)$", rep, re.M)):
        b = dict(re.findall(r"(\w+) ([-+\d.]+)", x[1]))
        ref = float(b["1k"])
        for c in COLS:
            m[c] = float(b[c]) - ref
    for ear in ("left", "right"):
        if (x := re.search(rf"^{ear}\s+(.*)$", rep, re.M)):
            m[ear] = {k: float(v) for k, v in re.findall(r"(\w+) ([-+\d.]+)", x[1])}
    if (x := re.search(r"^curve\s+(.*)$", rep, re.M)):
        # the EQ curve Timbre ended on (before personal corrections): its largest boost in the bass and in the treble
        c = [(float(k[:-1]) * 1000 if k.endswith("k") else float(k), float(v)) for k, v in re.findall(r"(\w+) ([-+\d.]+)", x[1])]
        m["cbass"] = max(v for f, v in c if f <= 250)
        m["ctreble"] = max(v for f, v in c if f >= 3000)
    if (x := re.search(r"side/mid in ([-\d.]+) dB\s+out ([-\d.]+) dB", rep)):
        m["side"] = float(x[2]) - float(x[1])
    return m


def flags(m):
    f = []
    if m.get("limpct", 0) > 5 or m.get("limdb", 0) < -3: f.append("LIM")
    if max(m.get("63", 0), m.get("125", 0)) > 4: f.append("BASS+")
    if max(m.get("4k", 0), m.get("8k", 0)) > 3: f.append("HARSH")
    if m.get("16k", 0) < -1.5: f.append("DULL")
    if m.get("side", 0) > 5: f.append("WIDE+")
    if m.get("boosts", 1) < 0.95: f.append("FADE")          # no headroom: the enhancement itself was turned down
    if m.get("LU", 0) + m.get("room", 0) < -1: f.append("QUIET")   # quieter than the volume make-up gives back
    return " ".join(f)


def diff_lufs(a_wav, b_wav):
    """Integrated loudness of A - B, or None if ffmpeg is missing."""
    if not shutil.which("ffmpeg"):
        return None
    r = subprocess.run(["ffmpeg", "-hide_banner", "-nostats", "-i", a_wav, "-i", b_wav, "-filter_complex",
                        "[1:a]volume=-1[n];[0:a][n]amix=inputs=2:normalize=0,ebur128", "-f", "null", "-"],
                       capture_output=True, text=True)
    x = re.findall(r"I:\s+([-\d.]+) LUFS", r.stderr)
    return float(x[-1]) if x else None


def short(p, n=22):
    t = os.path.splitext(os.path.basename(p))[0]
    t = t.split(" - ", 1)[1] if " - " in t else t
    return (t[:n - 1] + "…") if len(t) > n else t


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--tracks", default=os.path.join(ROOT, "Local/listen.txt"))
    ap.add_argument("--only", type=int, default=0, help="first N tracks")
    ap.add_argument("--kind", default="headphones")
    ap.add_argument("--volume", type=float, default=-14, help="device volume, dB (a typical listening level is -13..-15)")
    ap.add_argument("--start", type=float, default=40)
    ap.add_argument("--seconds", type=float, default=60)
    ap.add_argument("--set", default="", help="render overrides for the sound measured (B)")
    ap.add_argument("--vs", default=None, help="overrides for a reference A (use '' for the installed sound)")
    ap.add_argument("--fixed", action="store_true", help="without per-track tone tuning (auto level stays)")
    ap.add_argument("--preroll", type=float, default=15,
                    help="seconds played before the measured part (0: the start as heard right after switching on)")
    ap.add_argument("--bin", default=None, help="another Timbre binary, e.g. an older build to compare with")
    ap.add_argument("--args", default="", help="more render options for both sides, e.g. '--strength 1.5'")
    ap.add_argument("--vs-args", default="", help="more render options for the reference A only, e.g. '--voicing off'")
    ap.add_argument("--tsv", action="store_true", help="tab-separated, one track per line (for scripts)")
    ap.add_argument("-j", type=int, default=4)
    a = ap.parse_args()
    if a.bin and not os.access(a.bin, os.X_OK):
        sys.exit(f"not a Timbre binary: {a.bin}")
    if not os.access(BIN, os.X_OK):
        sys.exit("build first: tools/build.sh")
    songs = tracks(a.tracks, a.only)
    tmp = tempfile.mkdtemp(prefix="survey")
    try:
        def job(i, s):
            b = render(s, f"{tmp}/{i}.b.wav", a, a.set)
            ref = d = None
            if a.vs is not None:
                ref = render(s, f"{tmp}/{i}.a.wav", a, a.vs, a.vs_args)
                dl = diff_lufs(f"{tmp}/{i}.a.wav", f"{tmp}/{i}.b.wav")
                d = None if dl is None else dl - b["out"]
            return b, ref, d
        with cf.ThreadPoolExecutor(a.j) as ex:
            res = list(ex.map(lambda t: job(*t), enumerate(songs)))
    finally:
        shutil.rmtree(tmp, ignore_errors=True)

    if a.tsv:
        keys = ["LU", "limdb", "limpct", "limall", "limallpct"] + COLS + ["side", "room", "boosts", "trim", "cbass", "ctreble"]
        print("\t".join(["track"] + keys + (["diff", "ear"] if a.vs is not None else []) + ["flags"]))
        for s_, (m, ref, d) in zip(songs, res):
            ear = ""
            if ref is not None:
                lv = m.get("out", 0) - ref.get("out", 0)
                ears = [abs(m[e][k] - ref[e][k] - lv) for e in ("left", "right") if e in m and e in ref
                        for k in ("63", "125", "250", "500", "1k", "2k", "4k", "8k", "16k")]
                ear = f"{max(ears):.2f}" if ears else ""
            print("\t".join([short(s_, 40)] + [f"{m.get(k, 0):g}" for k in keys]
                             + ([f"{d:.1f}" if d is not None else "", ear] if ref is not None else []) + [flags(m)]))
        return
    head = f"{'track':22} {'LU':>5} {'lim':>9} " + " ".join(f"{c:>5}" for c in COLS) + f" {'side':>5}"
    if a.vs is not None:
        head += f" {'diff':>6} {'ear':>5}"
    print(f"{a.kind} at {a.volume:g} dB, {a.start:g}+{a.seconds:g} s, set [{a.set or 'installed'}]"
          + (f" vs [{a.vs or 'installed'}]" if a.vs is not None else ""))
    print(head + "  flags")
    rows = []
    for s, (m, ref, d) in zip(songs, res):
        line = f"{short(s):22} {m.get('LU', 0):+5.1f} {m.get('limdb', 0):5.1f}/{m.get('limpct', 0):>2}% "
        line += " ".join(f"{m.get(c, 0):+5.1f}" for c in COLS) + f" {m.get('side', 0):+5.1f}"
        if ref is not None:
            line += f" {d:+6.1f}" if d is not None else "     ?"
            # each ear, B - A by octave 63 Hz .. 16 kHz, after one level factor for the pair (the loudness change)
            lv = m.get("out", 0) - ref.get("out", 0)
            ears = [abs(m[e][k] - ref[e][k] - lv) for e in ("left", "right") if e in m and e in ref
                    for k in ("63", "125", "250", "500", "1k", "2k", "4k", "8k", "16k")]
            worst = max(ears) if ears else float("nan")
            line += f" {worst:5.1f}"
            m["ear"] = worst
            line += "  " + " ".join(f"{c}{m.get(c, 0) - ref.get(c, 0):+.1f}" for c in ["LU"] + COLS + ["side"]
                                    if abs(m.get(c, 0) - ref.get(c, 0)) >= 0.3)
        line += "  " + flags(m)
        print(line)
        rows.append(m)
    if len(rows) > 1:
        rng = lambda k: (min(r.get(k, 0) for r in rows), max(r.get(k, 0) for r in rows))
        print("range".ljust(22) + f" {rng('LU')[0]:+.1f}…{rng('LU')[1]:+.1f}  "
              + "  ".join(f"{c} {rng(c)[0]:+.1f}…{rng(c)[1]:+.1f}" for c in COLS + ["side"])
              + (f"  ear max {max(r.get('ear', 0) for r in rows):.1f}" if a.vs is not None else ""))


if __name__ == "__main__":
    main()
