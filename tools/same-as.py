#!/usr/bin/env python3
"""Does this build sound exactly like another one? Renders a few tracks with both and compares the files byte for
byte, one line per case. Use it after a change that must leave some outputs alone.

  tools/same-as.py                          # build/Timbre.app against build/release/Timbre.app, all default cases
  tools/same-as.py --old /path/to/Timbre    # against another binary (or .app)
  tools/same-as.py --only headphones        # cases whose name contains the text
  tools/same-as.py --new-args "--voicing off" --only "laptop large"   # options for the new build only
  tools/same-as.py --old build/Timbre.app --old-args "--voicing off" --only small   # one build, two option sets

Cases: headphones, speaker, external, laptop large, laptop small, each at three volumes, on the first --tracks N of
Local/listen.txt (40 s from 0:40). Exit status 1 if any case differs, so it can gate a commit.
The laptop cases pass --laptop-speakers, which builds up to 1.0.0 ignore (they render this Mac's own class): against
such a build only the case of this Mac's class says anything.
"""
import argparse, concurrent.futures, filecmp, os, subprocess, sys, tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CASES = {
    "headphones": "--kind headphones",
    "speaker": "--kind speaker",
    "external": "--kind external",
    "laptop large": "--kind laptop --laptop-speakers large",
    "laptop small": "--kind laptop --laptop-speakers small",
}
VOLUMES = [-30, -14, -3]


def binary(path):
    path = os.path.expanduser(path)
    inner = os.path.join(path, "Contents/MacOS/Timbre")
    path = inner if os.path.isdir(path) else path
    if not os.access(path, os.X_OK):
        sys.exit(f"no Timbre binary at {path}")
    return path


def render(exe, song, wav, args):
    cmd = [exe, "--render", song, wav, "--adaptive", "--start", "40", "--seconds", "40"] + args.split()
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0 or not os.path.exists(wav):
        sys.exit(f"render failed: {' '.join(cmd)}\n{(r.stdout + r.stderr)[-400:]}")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--new", default=os.path.join(ROOT, "build/Timbre.app"))
    ap.add_argument("--old", default=os.path.join(ROOT, "build/release/Timbre.app"))
    ap.add_argument("--new-args", default="", help="more render options for the new build only")
    ap.add_argument("--old-args", default="", help="more render options for the old build only")
    ap.add_argument("--only", default="", help="cases whose name contains this text")
    ap.add_argument("--tracks", type=int, default=3)
    ap.add_argument("-j", type=int, default=4)
    a = ap.parse_args()
    new, old = binary(a.new), binary(a.old)
    listing = os.path.join(ROOT, "Local/listen.txt")
    if not os.path.exists(listing):
        sys.exit(f"no track list: {listing} (one path per line)")
    songs = [os.path.expanduser(l.strip()) for l in open(listing) if l.strip() and not l.startswith("#")]
    songs = [s for s in songs if os.path.exists(s)][:a.tracks]
    if not songs:
        sys.exit(f"none of the tracks in {listing} exist")
    cases = [(n, c) for n, c in CASES.items() if a.only in n]
    if not cases:
        sys.exit(f"no case matches --only {a.only!r} (cases: {', '.join(CASES)})")

    def one(job):
        name, args, vol, i, song = job
        with tempfile.TemporaryDirectory() as tmp:
            args = f"{args} --volume-db {vol}"
            render(old, song, f"{tmp}/old.wav", f"{args} {a.old_args}")
            render(new, song, f"{tmp}/new.wav", f"{args} {a.new_args}")
            return name, vol, filecmp.cmp(f"{tmp}/old.wav", f"{tmp}/new.wav", shallow=False)

    jobs = [(n, c, v, i, s) for n, c in cases for v in VOLUMES for i, s in enumerate(songs)]
    with concurrent.futures.ThreadPoolExecutor(a.j) as ex:
        results = list(ex.map(one, jobs))
    bad = 0
    for name, _ in cases:
        for vol in VOLUMES:
            same = [r[2] for r in results if r[0] == name and r[1] == vol]
            bad += same.count(False)
            print(f"{name:13} {vol:>4} dB  " + ("same" if all(same) else f"DIFFERENT on {same.count(False)} of {len(same)} tracks"))
    print(f"{len(results) - bad} of {len(results)} renders identical" + (f" (new build with {a.new_args})" if a.new_args else "")
          + (f" (old build with {a.old_args})" if a.old_args else ""))
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    main()
