#!/usr/bin/env python3
"""Compares two speed tests of pitch detection, usually the phone's and the iMac's on the same clip.

    python3 Tools/Bench/speed_compare.py phone.json imac.json

The files come from the app (Settings > Speed test > Share) and from `Tools/directorlab speedtest <clip> --out imac.json`.
The last column is how many times longer the first machine takes. See docs/SpeedTest.md."""
import json
import sys


def key(s):
    return s["stage"], s.get("crop") or "", s.get("engine") or ""


def per_ten(r):
    """{stage: seconds of work per 10 minutes of video} in the whole detector, without reading the file."""
    length = (r.get("video") or {}).get("seconds")
    # The sound's times are for a whole second of it.
    return {s["stage"]: s["mean"] * (length if s["stage"] == "sound" else s["count"]) / 1000 / length * 600
            for s in r["mix"] if s["stage"] != "decode"} if length and r["kind"] == "clip" else {}


def table(title, a, b, unit):
    both = [k for k in a if k in b]
    if both:
        print("\n%s\n%-46s %9s %9s %7s" % (title, "", "first", "second", "ratio"))
    for k in both:
        name = " ".join(x for x in k if x) if isinstance(k, tuple) else k
        print("%-46s %9.1f %9.1f %6.2fx  %s" % (name, a[k], b[k], a[k] / b[k] if b[k] else 0, unit))


def heat(name, r):
    """When it first got warm or hot, and when the app first lowered each thing, in seconds of the test."""
    first = {}
    for s in r["samples"]:
        for what, level in (("phone", s["heat"]), ("cameras", s.get("cameraHeat") or 0)):
            for i in range(1, level + 1):
                first.setdefault("%s %s" % (what, ("warm", "hot", "critical")[i - 1]), s["t"])
        for x in s.get("savings") or []:
            first.setdefault("lowered " + x, s["t"])
    print("%-7s %s" % (name, ", ".join("%s at %d:%02d" % (k, round(t) // 60, round(t) % 60) for k, t in first.items()) or "never got warm"))


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    first, second = (json.load(open(p, encoding="utf-8")) for p in sys.argv[1:])
    for name, r in (("first", first), ("second", second)):
        v = r.get("video") or {}
        print("%-7s %s, %s, %s: %s %sx%s %.0f fps" % (name, r["machine"]["model"], r["kind"], r.get("detector") or "filming only", v.get("name", "camera"),
                                                      v.get("width", "?"), v.get("height", "?"), v.get("fps", 0)))
    for name, r in (("first", first), ("second", second)):
        s = r.get("score")
        print("%-7s called %d pitches%s" % (name, len(r["calls"]), ": %d of %d found, %d false" % (s["found"], s["pitches"], s["wrong"]) if s else ""))
    if (first.get("video") or {}).get("name") != (second.get("video") or {}).get("name"):
        print("Careful: not the same clip.")
    heat("first", first)
    heat("second", second)
    table("Vision on each part of the chip, median", {key(s): s["median"] for s in first["steps"]}, {key(s): s["median"] for s in second["steps"]}, "ms")
    if first.get("detector") == second.get("detector"):
        a, b = per_ten(first), per_ten(second)
        for d in (a, b):
            if d:
                d["all but the director"] = sum(v for k, v in d.items() if k != "director")
        table("The detector, work per 10 minutes of video", a, b, "s")
        a, b = ({"minute %d" % (i + 1): m["work"] for i, m in enumerate(r.get("minutes") or []) if m["seconds"] >= 20} for r in (first, second))
        table("The detector, work in each minute", a, b, "s")


if __name__ == "__main__":
    main()
