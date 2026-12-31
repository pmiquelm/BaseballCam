#!/usr/bin/env python3
"""What each version of the pitch detector costs to run, measured on this Mac, for the results page.

    LAB=<scanner> python3 Tools/Bench/cost.py [clip ...]    default Tke and 4uVR; needs their live notes (live.py prepare)

Times every step by itself on two minutes of each clip, one at a time, and writes costs.json: minutes per 10 minutes of video.
Run it with nothing else going on. The scanner decodes the video for each step again; a phone gets its pictures from the camera,
so decoding is measured too and shown apart.

LIMITS: how much of this Mac's time the pitch detector may take per 10 minutes of video and still run on an iPhone 18 Pro for a
whole game. An estimate from published benchmark scores (a phone worth 0.8 of this Mac over a game, a quarter of it free), not a
measurement on a phone."""
import datetime
import json
import os
import re
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import bench    # noqa: E402
import live     # noqa: E402

OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "costs.json")
LIMITS = (1.0, 2.0)          # min of this Mac per 10 min of video: up to the first fits, up to the second is tight
START, LENGTH = 120, 120     # s of the clip that are timed
PLACE_RATE = 5               # bodies a second at each place the pitcher could stand


def timed(cmd):
    t = time.time()
    p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    took = time.time() - t
    if p.returncode:
        sys.exit("%s failed: %s" % (" ".join(cmd[:3]), p.stderr.decode()[-400:]))
    parts = dict((k, int(v) / 100.0) for k, v in re.findall(r"(\w+) (\d+)%", p.stderr.decode()[-300:]))
    return took, parts


def measure(name, folder):
    lab, clip = live.lab(), live.Clip(name)
    ffmpeg = os.environ.get("FFMPEG", os.path.expanduser("~/DirectorLab/bin/ffmpeg"))
    video, out = os.path.join(folder, name + ".mp4"), os.path.join(folder, name)
    subprocess.check_call([ffmpeg, "-v", "error", "-y", "-ss", str(START), "-t", str(LENGTH), "-i", bench.video_path(name), "-c", "copy", video])
    os.makedirs(out)
    still, region = os.path.join(out, "still.json"), os.path.join(out, "region.json")
    for path, what in ((still, []), (region, clip.choices()[-1][1])):
        with open(path, "w") as f:
            json.dump(what, f)
    places = [p[:-6].replace("_", ",") for p in sorted(os.listdir(clip.path("places"))) if p.endswith(".jsonl")]

    def scan(*more):
        return timed([lab, "pitchscan", video, "--regions", region, "--out", out] + list(more))
    alone = scan("--pose-rate", "0")
    wide = scan("--wide", "--moves", still, "--pose-rate", "0")
    s = {"balls and motion": alone[0],
         "pitcher's body, 10 a second": scan("--pose-rate", "10")[0] - alone[0],
         "pitcher's body, 30 a second": scan("--pose-rate", "30")[0] - alone[0],
         "bodies at the plate": wide[0] * wide[1]["pose"],
         "second ball finder": wide[0] * wide[1]["blobs"] - alone[0] * alone[1]["blobs"],
         "camera movement": timed([lab, "moves", video, "--out", os.path.join(out, "moves.json")])[0],
         "looking for everybody": timed([lab, "people", video, "--every", "3", "--out", os.path.join(out, "people.jsonl")])[0],
         "following %d places" % len(places): timed([lab, "places", video, "--places", ";".join(places), "--moves", still, "--pose-rate",
                                                     str(PLACE_RATE), "--out", os.path.join(out, "places")])[0],
         "sound": timed([ffmpeg, "-v", "error", "-y", "-i", video, "-vn", "-ac", "1", "-ar", "16000", "-f", "s16le", os.path.join(out, "s")])[0],
         "first analysis": timed([lab, "analyze", video, "--out", os.path.join(out, "analysis")])[0]}
    s = dict((k, round(v * 600.0 / LENGTH / 60, 2)) for k, v in s.items())
    t = time.process_time()
    live.calls(live.Clip(name), live.CALLED["combined"])
    return {"steps": s, "places": len(places), "deciding": round((time.process_time() - t) / 60 * 600 / clip.end, 2)}


def steps_of(option):
    """The steps a version needs, besides the first analysis."""
    o = live.CALLED.get(option, option[4:] if option[:4] == "opt:" else option)
    if o in ("@pop",):
        return ["sound"]
    parts = o.strip("@").split("+")
    own = ["balls and motion", "camera movement", "looking for everybody", "following"]
    own += [] if o in ("@ball", "scored") else ["pitcher's body, 30 a second" if set(parts) & {"fine", "pose30"} else "pitcher's body, 10 a second"]
    own += ["bodies at the plate"] if "plate" in parts else []
    own += ["second ball finder"] if "ball2" in parts else []
    return own + ([] if o[:1] == "@" else ["sound"])


def cost(option):
    """{"min": of this Mac per 10 min of video, averaged over the measured clips, "analysis": the same for the first analysis, which
    the app does anyway, "bodies": requests a second, ...} or None if nothing was measured."""
    if not os.path.exists(OUT):
        return None
    with open(OUT, encoding="utf-8") as f:
        c = json.load(f)
    own, clips = steps_of(option), sorted(c["clips"])

    def total(clip, names):
        return sum(v for k, v in c["clips"][clip]["steps"].items() if any(k.startswith(n) for n in names))
    n = sum(c["clips"][k]["places"] for k in clips) / float(len(clips))
    bodies = sum((30 if "30" in s else 10) if "pitcher's body" in s else 10 if "plate" in s else PLACE_RATE * n if s == "following" else 0
                 for s in own)
    return {"min": round(sum(total(k, own) for k in clips) / len(clips), 1), "clips": dict((k, round(total(k, own), 1)) for k in clips),
            "analysis": round(sum(total(k, ["first analysis"]) for k in clips) / len(clips), 1),
            "deciding": round(sum(c["clips"][k]["deciding"] for k in clips) / len(clips), 1), "bodies": int(round(bodies)),
            "machine": c["machine"], "at": c["at"], "limits": c["limits"]}


if __name__ == "__main__":
    if sys.argv[1:2] == ["show"]:
        for o in live.EVERY:
            print(o, cost(o))
        sys.exit()
    with tempfile.TemporaryDirectory() as d:
        got = dict((n, measure(n, d)) for n in sys.argv[1:] or ["Tke", "4uVR"])
    chip = subprocess.check_output(["sysctl", "-n", "machdep.cpu.brand_string"]).decode().strip()
    with open(OUT, "w", encoding="utf-8") as f:
        json.dump({"machine": "%s, one clip at a time" % chip, "at": datetime.date.today().isoformat(), "limits": LIMITS, "clips": got}, f, indent=1)
        f.write("\n")
    print(open(OUT).read())
