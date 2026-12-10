#!/usr/bin/env python3
"""Record what the running Timbre hears and plays right now, to measure the live sound on the bench.

  tools/capture.py                     # 20 s -> Local/capture/<time>-in.wav (as the apps play it) and -out.wav (after Timbre)
  tools/capture.py --seconds 30 --link # ... and what the Bluetooth link's codec does to both (Timbre --link)
  tools/capture.py --link --aac eld --kbps 256,192
  tools/capture.py --wait 900 --link   # nothing plays yet: wait up to 15 minutes for the sound to start
  tools/capture.py --wait 1800 --after-log "link: the signal-path picture" --link
                                       # start when the app's log gets a new line with this text (here: the
                                       # signal-path picture came on screen), then print what the log said meanwhile

The running app writes the two files itself when it finds ~/Library/Logs/Timbre/capture.request (nothing is ever
recorded without it); this waits for them and moves them into Local/capture/ (not in git). Something has to be
playing: the recording starts with the first sound, and in silence the request stays unanswered (--wait).
The app's log says which output it was: ~/Library/Logs/Timbre/timbre.log, the last "engine: dev-..." line.
"""
import argparse, os, re, shutil, subprocess, sys, time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
LOGS = os.path.expanduser("~/Library/Logs/Timbre")
REQUEST, FILES = f"{LOGS}/capture.request", (f"{LOGS}/capture-in.wav", f"{LOGS}/capture-out.wav")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--seconds", type=float, default=20, help="1 to 60")
    ap.add_argument("--wait", type=float, default=0, help="seconds to wait for the sound to start (default: it must be playing)")
    ap.add_argument("--after-log", default="", help="wait (within --wait) for a new line of the app's log holding this text, then record")
    ap.add_argument("--link", action="store_true", help="put both recordings through the link's codec and print the report")
    ap.add_argument("--kbps", default="256")
    ap.add_argument("--aac", default="lc", choices=["lc", "eld"])
    ap.add_argument("--bin", default=f"{ROOT}/build/Timbre.app/Contents/MacOS/Timbre")
    a = ap.parse_args()
    if not 1 <= a.seconds <= 60:
        sys.exit("--seconds: 1 to 60")
    if subprocess.run(["pgrep", "-x", "Timbre"], capture_output=True).returncode != 0:
        sys.exit("Timbre is not running")
    give_up = time.time() + a.wait
    log = f"{LOGS}/timbre.log"

    def log_from(offset):
        try:
            with open(log, errors="replace") as f:
                if os.path.getsize(log) < offset: offset = 0      # the log was rotated
                f.seek(offset)
                return f.read()
        except OSError:
            return ""

    start = os.path.getsize(log) if os.path.exists(log) else 0
    if a.after_log:
        while a.after_log not in log_from(start):
            if time.time() > give_up:
                sys.exit(f"no new log line with \"{a.after_log}\" in {a.wait:g} s")
            time.sleep(1)
    while True:
        for f in FILES:
            if os.path.exists(f): os.remove(f)
        with open(REQUEST, "w") as f:
            f.write(f"{a.seconds:g}\n")
        deadline = max(give_up, time.time()) + a.seconds + 15
        taken = False
        while time.time() < deadline:
            if not taken and not os.path.exists(REQUEST):
                taken = True
                deadline = time.time() + a.seconds + 15      # it started: only the recording itself is left
            if all(os.path.exists(f) for f in FILES): break
            time.sleep(0.5)
        else:
            if os.path.exists(REQUEST): os.remove(REQUEST)
            sys.exit("the recording did not finish: " + ("the sound stopped on the way" if taken else
                     "nothing is playing, or the installed Timbre has no capture (TIMBRE_CAPTURE=1 tools/build.sh --install puts in a build that has)"))
        # the app's own line about it: how much of the recording carried sound
        note = ""
        try:
            wrote = [l for l in open(f"{LOGS}/timbre.log", errors="replace").read().splitlines()[-200:] if "capture: wrote" in l]
            note = wrote[-1].split("capture: ", 1)[1] if wrote else ""
        except OSError:
            pass
        m = re.search(r"sound in (\d+) %", note)
        if m and int(m.group(1)) < 50:
            if time.time() < give_up:
                print(f"mostly silence ({note}): a short sound started it, asking again", flush=True)
                continue
            for f in FILES: os.remove(f)
            sys.exit(f"the recording is mostly silence ({note}): play something and run it again, or use --wait")
        break
    out = f"{ROOT}/Local/capture"
    os.makedirs(out, exist_ok=True)
    stamp = time.strftime("%m%d-%H%M%S")
    kept = []
    for f, tag in zip(FILES, ("in", "out")):
        kept.append(f"{out}/{stamp}-{tag}.wav")
        shutil.move(f, kept[-1])
    print(f"recorded {a.seconds:g} s: {kept[0]} (as played by the apps), {kept[1]} (after Timbre)")
    if note: print("  " + note)
    if a.after_log:
        said = [l[:330] for l in log_from(start).splitlines() if "link:" in l or "app: sound at" in l or "track changed" in l]
        print("the app's log meanwhile:\n  " + "\n  ".join(said[-12:]))
    try:
        lines = [l for l in open(f"{LOGS}/timbre.log", errors="replace").read().splitlines()[-400:] if "engine: dev-" in l or "app: sound at" in l]
        for l in lines[-2:]: print("  " + l[:240])
    except OSError:
        pass
    if not a.link: return
    if not os.path.exists(a.bin):
        sys.exit(f"no bench binary: {a.bin} (tools/build.sh)")
    for k in a.kbps.split(","):
        for path, tag in zip(kept, ("as played", "after Timbre")):
            rep = subprocess.run([a.bin, "--link", path, "--kbps", k, "--aac", a.aac, "--stream", "1600"], capture_output=True, text=True).stdout
            print(f"\n== {tag}, AAC-{a.aac.upper()} {k} kbps")
            print("\n".join(l[:230] for l in rep.splitlines() if re.match(r"(kept|lost|total|peaks|stream    bars)", l)) or rep[-400:])


if __name__ == "__main__":
    main()
