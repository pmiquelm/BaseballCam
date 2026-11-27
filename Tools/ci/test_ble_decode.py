"""Checks Tools/ble_decode.py recovers a known encoding from a synthetic capture."""
import json, random, struct, subprocess, sys, tempfile, os

random.seed(1)
out, t = [], 1000.0
for s in [42.3, 55.1, 61.8, 48.0, 70.2, 66.6, 39.4, 58.9, 63.3, 51.7]:
    for _ in range(5):
        t += 0.5
        out.append({"kind": "notify", "host": t, "char": "FFF1", "hex": bytes([0xa5, 0x02, random.randint(0, 255), 0]).hex()})
    t += 0.3
    out.append({"kind": "notify", "host": t, "char": "FFF1", "hex": (bytes([0xa5, 0x01]) + struct.pack("<H", round(s * 10)) + b"\x33").hex()})
    t += 3.0
    out.append({"kind": "marker", "host": t, "value": round(s)})

path = os.path.join(tempfile.mkdtemp(), "capture.jsonl")
with open(path, "w") as f:
    f.write("\n".join(json.dumps(x) for x in out))
script = os.path.join(os.path.dirname(__file__), "..", "ble_decode.py")
result = subprocess.run([sys.executable, script, path], capture_output=True, text=True, check=True).stdout
print(result)
for expected in ["Speed characteristic UUID: FFF1", "Format: uint16LE", "Byte offset: 2", "Scale: 0.1"]:
    assert expected in result, f"missing: {expected}"
print("ble_decode OK")
