#!/usr/bin/env python3
"""Read or change Timbre's settings file safely.

  tools/prefs.py                          # show prefs (and whether Timbre is on)
  tools/prefs.py noiseAdaptation=false    # change prefs; also: scene=false, keepVolume=true, ...
  tools/prefs.py enabled=false            # top-level keys work too (enabled, welcomed)
  tools/prefs.py "device.AirPods.spaceChoice=0.5"   # one output device, by its name or UID
  tools/prefs.py voicing.body=3 voicing.air=0       # the large built-in speakers' sound, one number at a time
  tools/prefs.py voicing=off                        # ... the sound before it; voicing=default: the built-in numbers
  tools/prefs.py "device.My ears.fit=overEar"       # headphones: closed over-ear ones (inEar: earbuds, the default)
  tools/prefs.py overEar.width=0.5 overEar.scene=0  # the over-ear sound, one number at a time; overEar=default

The running app keeps its settings in memory and writes the whole file on every change, so an edit made while it
runs is lost. This quits Timbre first (it gives back any volume make-up on quit), edits
~/Library/Application Support/Timbre/state.json (a copy is kept as state.json.bak), and starts it again if it was
running. Unknown keys are refused, so a typo cannot add a setting nobody reads.
"""
import json, os, shutil, subprocess, sys, time

STATE = os.path.expanduser("~/Library/Application Support/Timbre/state.json")
APP = os.path.expanduser("~/Applications/Timbre.app")
TOP = {"enabled", "welcomed"}
DEVICE_OPTIONAL = {"spaceChoice", "fit"}    # device keys that are absent until first set
DEVICE_CHOICES = {"fit": ["inEar", "overEar"]}     # HeadphoneFit
OVER_EAR = ["body", "lowmid", "air", "width", "scene", "dose", "trackLift", "centre"]   # Composer.OverEar.keys
VOICING = ["body", "lowmid", "pres", "air", "vb", "bassCap", "trebleCap", "room", "base", "movieBody"]   # Composer.Voicing.keys
VOICING_OFF = {"body": 0, "lowmid": 0, "pres": 0, "air": 0, "vb": 0, "bassCap": 4, "trebleCap": 99, "room": 4, "base": 0}   # .off


def running():
    return subprocess.run(["pgrep", "-x", "Timbre"], capture_output=True).returncode == 0


def value(v, like):
    """The text as the type the file already has for this key (a wrong type would make the app drop the file)."""
    low = v.lower()
    if isinstance(like, bool) or like is None and low in ("true", "false"):
        if low in ("true", "yes", "on", "1"): return True
        if low in ("false", "no", "off", "0"): return False
        sys.exit(f"expected true or false: {v}")
    if isinstance(like, (int, float)) or like is None:
        try: return float(v)
        except ValueError:
            if like is not None: sys.exit(f"expected a number: {v}")
    return v


def main():
    if not os.path.exists(STATE):
        sys.exit(f"no settings yet: {STATE}")
    state = json.load(open(STATE))
    names = state.get("deviceNames", {})
    if len(sys.argv) == 1:
        devs = {f"{names.get(u, u)} ({u})": {k: v for k, v in d.items() if k in {"kind", "mode", "manual"} | DEVICE_OPTIONAL}
                for u, d in state.get("devices", {}).items()}
        print(json.dumps({"enabled": state.get("enabled"), "prefs": state.get("prefs", {}), "devices": devs},
                         indent=1, ensure_ascii=False))
        return
    changes = {}
    for arg in sys.argv[1:]:
        if "=" not in arg:
            sys.exit(f"expected key=value: {arg}")
        k, v = arg.split("=", 1)
        if k.startswith("device."):
            who, _, key = k[len("device."):].rpartition(".")
            uid = who if who in state.get("devices", {}) else next((u for u, n in names.items() if n == who), None)
            if uid is None or uid not in state.get("devices", {}):
                sys.exit(f"no such device: {who} (known: {', '.join(names.get(u, u) for u in state.get('devices', {}))})")
            if key not in state["devices"][uid] and key not in DEVICE_OPTIONAL:
                sys.exit(f"unknown device key: {key}")
            if key in DEVICE_CHOICES:
                if v not in DEVICE_CHOICES[key]:
                    sys.exit(f"{key}: one of {', '.join(DEVICE_CHOICES[key])}, got {v}")
                changes[("device", uid, key)] = v
                continue
            changes[("device", uid, key)] = value(v, state["devices"][uid].get(key))
            continue
        if k == "overEar":
            if v != "default":
                sys.exit("overEar=default (single numbers: overEar.width=0.5)")
            changes[("overEar", None)] = None
            continue
        if k.startswith("overEar."):
            key = k[len("overEar."):]
            if key not in OVER_EAR:
                sys.exit(f"unknown overEar key: {key} (known: {', '.join(OVER_EAR)})")
            changes[("overEar", key)] = value(v, 0.0)
            continue
        if k == "voicing":
            if v not in ("off", "default"):
                sys.exit("voicing=off or voicing=default (single numbers: voicing.body=3)")
            changes[("voicing", None)] = dict(VOICING_OFF) if v == "off" else None
            continue
        if k.startswith("voicing."):
            key = k[len("voicing."):]
            if key not in VOICING:
                sys.exit(f"unknown voicing key: {key} (known: {', '.join(VOICING)})")
            changes[("voicing", key)] = value(v, 0.0)
            continue
        if k not in TOP and k not in state.get("prefs", {}):
            sys.exit(f"unknown key: {k} (known: {', '.join(sorted(TOP | set(state.get('prefs', {}))))})")
        changes[k] = value(v, state.get(k) if k in TOP else state["prefs"].get(k))
    was = running()
    if was:
        subprocess.run(["pkill", "-x", "Timbre"])
        for _ in range(50):
            if not running(): break
            time.sleep(0.1)
        if running():
            sys.exit("Timbre did not quit in 5 s; nothing changed")
    state = json.load(open(STATE))                 # re-read: the app may have saved on quit
    shutil.copy2(STATE, STATE + ".bak")
    for k, v in changes.items():
        if isinstance(k, tuple) and k[0] in ("voicing", "overEar"):
            prefs = state.setdefault("prefs", {})
            if k[1] is None:
                prefs.pop(k[0], None) if v is None else prefs.__setitem__(k[0], v)
            else:
                prefs.setdefault(k[0], {})[k[1]] = v
        elif isinstance(k, tuple):
            state["devices"][k[1]][k[2]] = v
        else:
            (state if k in TOP else state.setdefault("prefs", {}))[k] = v
    tmp = STATE + ".tmp"
    json.dump(state, open(tmp, "w"), ensure_ascii=False, indent=2)
    os.replace(tmp, STATE)
    def label(k):
        if isinstance(k, tuple) and k[0] in ("voicing", "overEar"): return k[0] + ("." + k[1] if k[1] else "")
        return names.get(k[1], k[1]) + "." + k[2] if isinstance(k, tuple) else k
    print("set " + ", ".join(f"{label(k)}={'default' if v is None else v}" for k, v in changes.items()))
    if was:
        for _ in range(5):
            if subprocess.run(["open", "-g", APP], capture_output=True).returncode == 0: break
            time.sleep(1)
        for _ in range(50):
            if running(): break
            time.sleep(0.1)
        print("Timbre restarted" if running() else f"Timbre did not start again: {APP}")


if __name__ == "__main__":
    main()
