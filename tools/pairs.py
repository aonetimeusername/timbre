#!/usr/bin/env python3
"""One listening file across many tracks: version A against version B, loudness-matched, 8 s each, A B A B per track.

  tools/pairs.py render before                 # the current build's sound, saved as demo/pairs/before/
  tools/pairs.py render wide --set width=2     # any render overrides
  ... change the code, tools/build.sh ...
  tools/pairs.py render after
  tools/pairs.py make before after             # -> demo/pairs/before-vs-after.m4a + .txt (tracks and order)

Tracks: the first 8 of Local/listen.txt (--tracks, --only). Renders: headphones at -14 dB, 40 s in, 60 s long
(--kind, --volume, --start, --seconds; use the same for both sides). For each track the 8 s window is the one where
A and B differ most (the change is easiest to hear there), B is matched to A's loudness (BS.1770) in that window,
then: A, gap, B, gap, A, gap, B, and a longer pause with two short ticks before the next track.
--blind shuffles which side plays first per track; the answer goes into the .txt only.
"""
import argparse, json, os, random, re, shutil, subprocess, sys, tempfile, concurrent.futures as cf

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BIN = os.path.join(ROOT, "build/Timbre.app/Contents/MacOS/Timbre")
OUT = os.path.join(ROOT, "demo/pairs")


def tracks(path, only):
    out = []
    for line in open(path, encoding="utf-8"):
        line = line.strip()
        if line and not line.startswith("#"):
            p = os.path.expanduser(line)
            if os.path.exists(p):
                out.append(p)
            else:
                print(f"missing, skipped: {p}", file=sys.stderr)
    return out[:only]


def ff(*args):
    r = subprocess.run(["ffmpeg", "-hide_banner", "-nostats", "-y", *args], capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError(r.stderr[-800:])
    return r.stderr


def lufs(path, ss=None, t=None, other=None):
    """Integrated loudness of a file (or of path - other), a window of it if ss/t are given."""
    win = (["-ss", str(ss), "-t", str(t)] if ss is not None else [])
    if other is None:
        e = ff(*win, "-i", path, "-af", "ebur128", "-f", "null", "-")
    else:
        e = ff(*win, "-i", path, *win, "-i", other, "-filter_complex",
               "[1:a]volume=-1[n];[0:a][n]amix=inputs=2:normalize=0,ebur128", "-f", "null", "-")
    x = re.findall(r"I:\s+([-\d.]+) LUFS", e)
    return float(x[-1]) if x else -70.0


def short(p):
    t = os.path.splitext(os.path.basename(p))[0]
    return t


def cmd_render(a):
    if not os.access(BIN, os.X_OK):
        sys.exit("build first: tools/build.sh")
    songs = tracks(a.tracks, a.only)
    d = os.path.join(OUT, a.name)
    os.makedirs(d, exist_ok=True)

    def one(i, s):
        cmd = [BIN, "--render", s, f"{d}/{i}.wav", "--kind", a.kind, "--adaptive", "--start", str(a.start),
               "--seconds", str(a.seconds), "--volume-db", str(a.volume), "--preroll", "15"] + (["--set", a.set] if a.set else [])
        r = subprocess.run(cmd, capture_output=True, text=True)
        if r.returncode != 0:
            raise RuntimeError(f"{s}: {r.stdout}{r.stderr}")
    with cf.ThreadPoolExecutor(4) as ex:
        list(ex.map(lambda t: one(*t), enumerate(songs)))
    meta = dict(tracks=songs, kind=a.kind, volume=a.volume, start=a.start, seconds=a.seconds, set=a.set)
    json.dump(meta, open(f"{d}/meta.json", "w"), ensure_ascii=False, indent=1)
    print(f"→ {d}/ ({len(songs)} tracks, set [{a.set or 'build as is'}])")


def cmd_make(a):
    da, db = os.path.join(OUT, a.a), os.path.join(OUT, a.b)
    ma, mb = (json.load(open(f"{x}/meta.json")) for x in (da, db))
    for k in ("tracks", "kind", "volume", "start", "seconds"):
        if ma[k] != mb[k]:
            sys.exit(f"{a.a} and {a.b} were rendered differently ({k}): render both the same way")
    rnd = random.Random(a.seed)
    tmp = tempfile.mkdtemp(prefix="pairs")
    parts, lines = [], [f"{a.a} vs {a.b}: {ma['kind']} at {ma['volume']:g} dB; per track 8 s four times, X Y X Y"]
    try:
        ff("-f", "lavfi", "-t", "0.6", "-i", "anullsrc=r=48000:cl=stereo", f"{tmp}/gap.wav")
        ff("-f", "lavfi", "-t", "1.6", "-i", "anullsrc=r=48000:cl=stereo", "-f", "lavfi", "-t", "0.05", "-i",
           "sine=f=1500:r=48000", "-filter_complex",
           "[1:a]volume=0.06,aformat=channel_layouts=stereo,apad=pad_dur=0.12[b];[b][b]concat=n=2:v=0:a=1[t];"
           "[0:a][t]concat=n=2:v=0:a=1", f"{tmp}/next.wav")
        for i, song in enumerate(ma["tracks"]):
            fa, fb = f"{da}/{i}.wav", f"{db}/{i}.wav"
            dur = float(ma["seconds"])
            best, at = -99.0, 4.0
            for s in range(4, int(dur) - 8, 4):           # skip the first seconds: auto level settles there
                v = lufs(fa, s, 8, fb) - lufs(fa, s, 8)
                if v > best:
                    best, at = v, s
            g = lufs(fa, at, 8) - lufs(fb, at, 8)
            for side, src, gain in (("a", fa, 0.0), ("b", fb, g)):
                ff("-ss", str(at), "-t", "8", "-i", src, "-af",
                   f"volume={gain:.2f}dB,afade=t=in:d=0.03,afade=t=out:st=7.95:d=0.05", f"{tmp}/{i}{side}.wav")
            first = "b" if a.blind and rnd.random() < 0.5 else "a"
            second = "a" if first == "b" else "b"
            seq = [f"{tmp}/{i}{first}.wav", f"{tmp}/gap.wav", f"{tmp}/{i}{second}.wav", f"{tmp}/gap.wav"] * 2
            parts += seq[:-1] + [f"{tmp}/next.wav"]
            name = {"a": a.a, "b": a.b}
            lines.append(f"{i + 1}. {short(song)} — {at}…{at + 8} s; X = {name[first]}, Y = {name[second]}; "
                         f"difference {best:+.1f} LU under the music; level matched by {g:+.1f} dB")
        lst = f"{tmp}/list.txt"
        open(lst, "w").write("".join(f"file '{p}'\n" for p in parts))
        out = os.path.join(OUT, f"{a.a}-vs-{a.b}{'-blind' if a.blind else ''}")
        ff("-f", "concat", "-safe", "0", "-i", lst, "-c:a", "aac", "-b:a", "256k", f"{out}.m4a")
        open(f"{out}.txt", "w", encoding="utf-8").write("\n".join(lines) + "\n")
        print("\n".join(lines))
        print(f"→ {out}.m4a, {out}.txt")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    r = sub.add_parser("render", help="render the track set with the current build")
    r.add_argument("name")
    r.add_argument("--set", default="")
    r.add_argument("--tracks", default=os.path.join(ROOT, "Local/listen.txt"))
    r.add_argument("--only", type=int, default=8)
    r.add_argument("--kind", default="headphones")
    r.add_argument("--volume", type=float, default=-14)
    r.add_argument("--start", type=float, default=40)
    r.add_argument("--seconds", type=float, default=60)
    m = sub.add_parser("make", help="build the listening file from two renders")
    m.add_argument("a")
    m.add_argument("b")
    m.add_argument("--blind", action="store_true")
    m.add_argument("--seed", type=int, default=None)
    a = ap.parse_args()
    if not shutil.which("ffmpeg"):
        sys.exit("ffmpeg is needed (brew install ffmpeg)")
    cmd_render(a) if a.cmd == "render" else cmd_make(a)


if __name__ == "__main__":
    main()
