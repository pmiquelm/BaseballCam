#!/usr/bin/env python3
"""
Find how a radar gun encodes speed in its Bluetooth packets.

Input: a capture from BaseballCam's Bluetooth explorer (Settings > Pitch radar > Bluetooth explorer > Start capture).
While capturing, throw balls past the radar and after each one type the speed the radar's screen shows and tap Log.
Those "markers" are the ground truth: this script tries every byte offset / number format / scale on every
characteristic (and advertisement data) and reports which interpretation reproduces the logged speeds.

    python3 Tools/ble_decode.py ~/Downloads/ble-2026-03-01_14-02-11.jsonl

No third-party packages needed.
"""
import argparse
import json
import struct
import sys
from collections import defaultdict

SCALES = [
    (1, "raw"),
    (0.1, "tenths"),
    (0.01, "hundredths"),
    (0.5, "halves"),
    (2.23694, "m/s -> mph"),
    (0.223694, "dm/s -> mph"),
    (0.0223694, "cm/s -> mph"),
    (0.621371, "km/h -> mph"),
    (0.0621371, "0.1 km/h -> mph"),
    (1 / 16, "1/16"),
    (1 / 256, "1/256"),
]


def decoders(n):
    """(name, size, fn) for each numeric format that fits."""
    out = [("uint8", 1, lambda b, o: b[o])]
    if n >= 2:
        out += [
            ("uint16LE", 2, lambda b, o: struct.unpack_from("<H", b, o)[0]),
            ("uint16BE", 2, lambda b, o: struct.unpack_from(">H", b, o)[0]),
            ("int16LE", 2, lambda b, o: struct.unpack_from("<h", b, o)[0]),
        ]
    if n >= 4:
        out += [
            ("uint32LE", 4, lambda b, o: struct.unpack_from("<I", b, o)[0]),
            ("float32LE", 4, lambda b, o: struct.unpack_from("<f", b, o)[0]),
        ]
    return out


def ascii_number(b, o):
    s = bytes(b[o:]).decode("ascii", errors="ignore")
    num = ""
    started = False
    for ch in s:
        if ch.isdigit() or (ch == "." and started):
            num += ch
            started = True
        elif started:
            break
    try:
        return float(num) if num else None
    except ValueError:
        return None


def load(path):
    markers, packets = [], defaultdict(list)
    with open(path) as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            try:
                e = json.loads(line)
            except json.JSONDecodeError:
                continue
            kind = e.get("kind")
            if kind == "marker" and e.get("value") is not None:
                markers.append((e["host"], float(e["value"])))
            elif kind in ("notify", "read") and e.get("hex"):
                packets[e.get("char", "?")].append((e["host"], bytes.fromhex(e["hex"])))
            elif kind == "adv" and e.get("hex"):
                # "mfr 4c00... svc ... data UUID=hex"
                tokens = e["hex"].split()
                for i, tok in enumerate(tokens):
                    if tok == "mfr" and i + 1 < len(tokens):
                        try:
                            packets["adv-mfr " + (e.get("note") or e.get("device", ""))].append(
                                (e["host"], bytes.fromhex(tokens[i + 1])))
                        except ValueError:
                            pass
                    if tok == "data" and i + 1 < len(tokens) and "=" in tokens[i + 1]:
                        uuid, hx = tokens[i + 1].split("=", 1)
                        try:
                            packets["adv-data " + uuid].append((e["host"], bytes.fromhex(hx)))
                        except ValueError:
                            pass
    return markers, packets


def summarize(packets):
    print("Characteristics / sources seen:\n")
    for key, items in sorted(packets.items(), key=lambda kv: -len(kv[1])):
        lengths = sorted({len(b) for _, b in items})
        distinct = len({b for _, b in items})
        maxlen = max(lengths)
        changing = []
        for i in range(maxlen):
            vals = {b[i] for _, b in items if len(b) > i}
            if len(vals) > 1:
                changing.append(i)
        print(f"  {key}")
        print(f"     {len(items)} packets, {distinct} distinct, lengths {lengths}, changing byte offsets {changing[:24]}")
        for _, b in items[-3:]:
            print(f"     e.g. {b.hex(' ')}")
        print()


def search(markers, packets, before, after, unit_max):
    results = []
    for key, items in packets.items():
        maxlen = max(len(b) for _, b in items)
        candidates = []
        for o in range(maxlen):
            for name, size, fn in decoders(maxlen - o):
                for scale, scale_name in SCALES:
                    candidates.append((name, o, scale, scale_name, size, fn))
            candidates.append(("ascii", o, 1, "raw", 1, ascii_number))

        for name, o, scale, scale_name, size, fn in candidates:
            matched = 0
            matched_values = set()
            prefixes = []
            for mt, mv in markers:
                tol = max(0.6, mv * 0.01)
                hit = None
                for pt, b in items:
                    if pt < mt - before or pt > mt + after or len(b) < o + size:
                        continue
                    try:
                        raw = fn(b, o)
                    except (struct.error, IndexError):
                        continue
                    if raw is None:
                        continue
                    v = raw * scale
                    if abs(v - mv) <= tol:
                        hit = b
                if hit is not None:
                    matched += 1
                    matched_values.add(round(mv))
                    prefixes.append(hit[:o])
            if matched == 0 or len(matched_values) < min(2, len({round(v) for _, v in markers})):
                continue
            # How often does this interpretation produce a plausible speed on random packets? (lower = more specific)
            plausible = 0
            for _, b in items:
                if len(b) < o + size:
                    continue
                try:
                    raw = fn(b, o)
                except (struct.error, IndexError):
                    continue
                if raw is not None and 5 <= raw * scale <= unit_max:
                    plausible += 1
            spec = plausible / max(1, len(items))
            prefix = common_prefix(prefixes)
            results.append((matched / len(markers), -spec, key, name, o, scale, scale_name, prefix, matched))
    results.sort(reverse=True)
    return results


def common_prefix(items):
    if not items:
        return b""
    p = items[0]
    for x in items[1:]:
        n = 0
        while n < min(len(p), len(x)) and p[n] == x[n]:
            n += 1
        p = p[:n]
    return p


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("capture", help="ble-*.jsonl from the BaseballCam Bluetooth explorer")
    ap.add_argument("--before", type=float, default=10, help="seconds before a marker to look for the packet (default 10)")
    ap.add_argument("--after", type=float, default=1, help="seconds after a marker (default 1)")
    ap.add_argument("--max-speed", type=float, default=120)
    ap.add_argument("--top", type=int, default=10)
    args = ap.parse_args()

    markers, packets = load(args.capture)
    if not packets:
        sys.exit("No packets in this capture. Was the radar connected, and did any characteristic notify?")
    summarize(packets)
    if not markers:
        print("No speed markers logged. Log what the radar shows after each throw to let this script decode it.")
        return

    print(f"{len(markers)} markers: {', '.join(f'{v:g}' for _, v in markers)}\n")
    results = search(markers, packets, args.before, args.after, args.max_speed)
    if not results:
        print("No interpretation matched. Things to try:\n"
              "  * Does any characteristic change when the radar measures? (see 'changing byte offsets' above)\n"
              "  * If nothing notifies, the radar may need a start command: capture the official app's traffic\n"
              "    (iPhone: Apple's Bluetooth logging profile + PacketLogger; Android: HCI snoop log + Wireshark)\n"
              "    and replay its writes with the explorer's Write section.\n"
              "  * Try a wider window: --before 20")
        return

    print(f"Best interpretations (score = share of markers reproduced; specificity = how rarely it decodes noise):\n")
    for score, negspec, key, name, o, scale, scale_name, prefix, matched in results[:args.top]:
        print(f"  {score*100:5.1f}%  {matched}/{len(markers)}  {key}  {name} @ offset {o}  × {scale:g} ({scale_name})"
              f"  noise {(-negspec)*100:.0f}%  prefix {prefix.hex() or '-'}")

    score, negspec, key, name, o, scale, scale_name, prefix, matched = results[0]
    print("\nEnter in BaseballCam › Settings › Pitch radar:")
    if key.startswith("adv"):
        print(f"  (the speed is in the advertisement data of {key}. Advertisement decoding isn't wired up in the app yet)")
    else:
        print(f"  Speed characteristic UUID: {key}")
    fmt = name
    print(f"  Format: {fmt}\n  Byte offset: {o}\n  Scale: {scale:g}")
    if scale_name.endswith("km/h -> mph") or scale_name.endswith("-> mph"):
        print("  Unit: mph")
    if prefix:
        if -negspec > 0.1:
            print(f"  Packet must start with: {prefix.hex()}   (recommended: {(-negspec)*100:.0f}% of this characteristic's"
                  " packets would otherwise decode as plausible speeds)")
        else:
            print(f"  Packet must start with: {prefix.hex()}   (optional)")
    if score < 1:
        print(f"\nOnly {matched} of {len(markers)} markers matched: double-check the ones that didn't (typos?) or log more.")


if __name__ == "__main__":
    main()
