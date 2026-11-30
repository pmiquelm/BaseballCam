#!/usr/bin/env python3
"""
Writes Tools/ci/smartcoach_vectors.json: test vectors for the app's Pocket Radar Smart Coach handshake
(BaseballCam/Shared/SmartCoach.swift). CI checks the Swift code against them with `DirectorLab smartcoach-selftest`.

This is an independent Python version of the same protocol. The protocol was worked out from the official Android
app by https://github.com/laszlof/python-pocketradar-smartcoach. It also plays the radar's side of the handshake
(the reverse of the key derivation), so the vectors include a complete simulated session.

    pip install cryptography
    python3 Tools/ci/make_smartcoach_vectors.py
"""
import json, os, random
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes

FEISTEL_KEY = bytes.fromhex("808cee9e8a3a5788a2d761138ee79575")
MAGIC = bytes.fromhex("c5b91fca8103b1cf")


def aes(block, key, decrypt=False):
    c = Cipher(algorithms.AES(key), modes.ECB())
    op = c.decryptor() if decrypt else c.encryptor()
    return op.update(bytes(block)) + op.finalize()


def derive(cipher24):
    """Phone side: 24 bytes from the radar -> (session key, valid)."""
    active, right, left = bytearray(cipher24[0:8]), bytearray(cipher24[8:16]), bytearray(cipher24[16:24])
    for c in range(5, -1, -1):
        for tweak, which in ((2 * c + 2, "left"), (2 * c + 1, "right")):
            half = left if which == "left" else right
            block = bytearray(active) + half
            block[7] ^= tweak
            d = aes(block, FEISTEL_KEY, decrypt=True)
            active = bytearray(d[0:8])
            if which == "left":
                left = bytearray(d[8:16])
            else:
                right = bytearray(d[8:16])
    return bytes(right) + bytes(left), bytes(active) == MAGIC


def make_cipher(session_key):
    """Radar side: the 24 bytes it sends so that the phone derives `session_key`."""
    active, right, left = bytearray(MAGIC), bytearray(session_key[0:8]), bytearray(session_key[8:16])
    for c in range(0, 6):
        for tweak, which in ((2 * c + 1, "right"), (2 * c + 2, "left")):
            half = left if which == "left" else right
            e = bytearray(aes(bytes(active) + bytes(half), FEISTEL_KEY))
            e[7] ^= tweak
            active = e[0:8]
            if which == "left":
                left = e[8:16]
            else:
                right = e[8:16]
    return bytes(active) + bytes(right) + bytes(left)


def msg(t, sub, **at):
    m = bytearray(16)
    m[2], m[3] = t, sub
    for k, v in at.items():
        m[int(k[1:])] = v
    return bytes(m)


def main():
    rnd = random.Random(7)
    rb = lambda n: bytes(rnd.randrange(256) for _ in range(n))

    derive_vectors = []
    for _ in range(3):
        key = rb(16)
        cipher = make_cipher(key)
        k, ok = derive(cipher)
        assert ok and k == key
        derive_vectors.append({"cipher": cipher.hex(), "key": key.hex(), "valid": True})
    for _ in range(2):
        cipher = rb(24)
        k, ok = derive(cipher)
        derive_vectors.append({"cipher": cipher.hex(), "key": k.hex(), "valid": ok})

    # A whole session, as the radar would send it.
    password = rb(9)
    key = rb(16)
    cipher = make_cipher(key)
    enc = lambda m: aes(m, key)
    plain_key_msg = lambda sub, part: msg(7, sub) [:6] + part + bytes(2)
    packets = [
        plain_key_msg(0, cipher[0:8]),
        plain_key_msg(1, cipher[8:16]),
        plain_key_msg(2, cipher[16:24]),
        enc(msg(8, 7)),                              # ack
        enc(msg(3, 0, b10=80, b11=1, b12=0, b13=1)),  # status: battery 80, USB, mph, measuring
        enc(msg(1, 0, b13=72)),                       # pitch: 72
        enc(msg(1, 0, b13=72)),                       # same packet again: not a new pitch
        enc(msg(1, 0, b13=0)),                        # no reading
        enc(msg(1, 0, b13=72)),                       # a second 72: a new pitch
        enc(msg(9, 0, b13=4)),                        # push: units changed to km/h
        enc(msg(1, 0, b13=118)),                      # pitch: 118 km/h
    ]
    pwd_cmd = bytearray([0, 0, 37, 0, 0] + list(password) + [0, 0])
    writes = [
        bytes(pwd_cmd),
        msg(14, 5),
        msg(14, 6),
        enc(msg(14, 7)),
    ]
    session = {
        "password": password.hex(),
        "packets": [p.hex() for p in packets],
        "expectedWrites": [w.hex() for w in writes],
        "expectedHeartbeat": enc(msg(1, 0)).hex(),
        "expectedSpeeds": [{"speed": 72, "unit": "mph"}, {"speed": 72, "unit": "mph"}, {"speed": 118, "unit": "kmh"}],
        "expectedBattery": 80,
    }
    # The advertisement as iOS delivers it: company ID 0xCDAB little-endian, then status, then the password.
    adv = bytes([0xAB, 0xCD, 1]) + password + bytes(3)

    out = {"derive": derive_vectors, "session": session, "advertisement": {"hex": adv.hex(), "password": password.hex(), "available": True}}
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "smartcoach_vectors.json")
    with open(path, "w") as f:
        json.dump(out, f, indent=2)
        f.write("\n")
    print("wrote", path)


if __name__ == "__main__":
    main()
