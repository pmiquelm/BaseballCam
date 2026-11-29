#!/usr/bin/env python3
"""Fill in a TestFlight build's "What to Test" with where the build came from.

    testflight-notes.py <bundle id> <build number>

Pull request builds say "PR #12: <title>", the branch and the commit; builds from main say
"main" and the commit's message. The TestFlight app on the phone shows this text above the
Install button, so you can tell a branch build from a main build.

Reads ASC_KEY_PATH, ASC_KEY_ID and ASC_ISSUER_ID (from asc-key.sh) and the GitHub Actions
environment. Waits for App Store Connect to list the uploaded build, which takes a few
minutes. Never fails the workflow: problems are printed as warnings.
Standard library only, plus the openssl command line tool to sign the API token.
Shared by BaseballCam and quiosc: keep the two copies identical.
"""
import base64
import json
import os
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

API = "https://api.appstoreconnect.apple.com/v1"
WAIT_SECONDS = 20 * 60
POLL_SECONDS = 30


def b64url(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def der_to_raw(sig):
    """ECDSA signature: openssl gives DER (SEQUENCE of two INTEGERs), JWT wants r||s."""
    def read_len(i):
        n = sig[i]
        if n < 0x80:
            return n, i + 1
        k = n & 0x7F
        return int.from_bytes(sig[i + 1:i + 1 + k], "big"), i + 1 + k

    assert sig[0] == 0x30
    _, i = read_len(1)
    out = b""
    for _ in range(2):
        assert sig[i] == 0x02
        n, i = read_len(i + 1)
        out += sig[i:i + n].lstrip(b"\0").rjust(32, b"\0")
        i += n
    return out


def token():
    header = {"alg": "ES256", "kid": os.environ["ASC_KEY_ID"], "typ": "JWT"}
    now = int(time.time())
    claims = {"iss": os.environ["ASC_ISSUER_ID"], "iat": now, "exp": now + 15 * 60,
              "aud": "appstoreconnect-v1"}
    signing_input = (b64url(json.dumps(header).encode()) + "." +
                     b64url(json.dumps(claims).encode())).encode()
    der = subprocess.run(["openssl", "dgst", "-sha256", "-sign", os.environ["ASC_KEY_PATH"]],
                         input=signing_input, capture_output=True, check=True).stdout
    return signing_input.decode() + "." + b64url(der_to_raw(der))


def call(method, path, body=None):
    req = urllib.request.Request(
        API + path, method=method,
        data=json.dumps(body).encode() if body is not None else None,
        headers={"Authorization": "Bearer " + token(), "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            return json.loads(r.read() or b"{}")
    except urllib.error.HTTPError as e:
        raise RuntimeError(f"{method} {path}: HTTP {e.code} {e.read().decode(errors='replace')[:500]}")


def notes():
    env = os.environ
    event = {}
    try:
        with open(env["GITHUB_EVENT_PATH"]) as f:
            event = json.load(f)
    except (KeyError, OSError, ValueError):
        pass
    run = f"{env.get('GITHUB_SERVER_URL', 'https://github.com')}/{env.get('GITHUB_REPOSITORY', '')}/actions/runs/{env.get('GITHUB_RUN_ID', '')}"
    pr = event.get("pull_request")
    if pr:
        lines = [f"PR #{pr['number']}: {pr.get('title', '')}",
                 f"Branch {pr['head']['ref']} · {pr['head']['sha'][:7]}",
                 "Not on main yet."]
    else:
        ref = env.get("GITHUB_REF_NAME", "?")
        sha = env.get("GITHUB_SHA", "")[:7]
        message = (event.get("head_commit") or {}).get("message", "").strip()
        lines = [f"{ref} · {sha}"]
        if env.get("GITHUB_EVENT_NAME") == "workflow_dispatch":
            lines[0] += " (run by hand)"
        if message:
            lines += ["", message]
    lines += ["", run]
    return "\n".join(lines)[:4000]


def main():
    bundle_id, build_number = sys.argv[1], sys.argv[2]
    text = notes()
    print(text, "\n")

    apps = call("GET", "/apps?" + urllib.parse.urlencode({"filter[bundleId]": bundle_id}))["data"]
    app = next((a for a in apps if a["attributes"]["bundleId"] == bundle_id), None)
    if not app:
        raise RuntimeError(f"No app with bundle ID {bundle_id} in App Store Connect")
    locale = app["attributes"].get("primaryLocale") or "en-US"

    query = urllib.parse.urlencode({"filter[app]": app["id"], "filter[version]": build_number,
                                    "limit": 1})
    deadline = time.time() + WAIT_SECONDS
    while True:
        builds = call("GET", "/builds?" + query)["data"]
        if builds:
            break
        if time.time() > deadline:
            raise RuntimeError(f"Build {build_number} didn't show up in App Store Connect within "
                               f"{WAIT_SECONDS // 60} minutes")
        print(f"Waiting for App Store Connect to list build {build_number}…", flush=True)
        time.sleep(POLL_SECONDS)
    build_id = builds[0]["id"]

    existing = call("GET", f"/builds/{build_id}/betaBuildLocalizations")["data"]
    mine = next((l for l in existing if l["attributes"].get("locale") == locale), None)
    if mine:
        call("PATCH", f"/betaBuildLocalizations/{mine['id']}", {"data": {
            "type": "betaBuildLocalizations", "id": mine["id"],
            "attributes": {"whatsNew": text}}})
    else:
        call("POST", "/betaBuildLocalizations", {"data": {
            "type": "betaBuildLocalizations",
            "attributes": {"locale": locale, "whatsNew": text},
            "relationships": {"build": {"data": {"type": "builds", "id": build_id}}}}})
    print(f"What to Test set on build {build_number} ({locale}).")


if __name__ == "__main__":
    try:
        main()
    except Exception as e:  # noqa: BLE001 - never fail the workflow over release notes
        print(f"::warning::Couldn't set the TestFlight notes: {e}")
