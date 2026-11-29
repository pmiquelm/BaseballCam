#!/bin/bash
# Writes the App Store Connect API key to $RUNNER_TEMP/asc and exports, for later steps:
#   ASC_KEY_PATH, ASC_KEY_ID, ASC_ISSUER_ID, APPLE_TEAM_ID
# Reads the repository secrets of the same names (ASC_KEY_P8 is the .p8 file's text).
# Tolerates paste damage: stray spaces/newlines around the IDs, and a key pasted with lost or
# Windows line breaks. The key is rebuilt as a clean PEM from its base64 body.
# Shared by BaseballCam and quiosc: keep the two copies identical.
set -euo pipefail

missing=""
for s in APPLE_TEAM_ID ASC_KEY_ID ASC_ISSUER_ID ASC_KEY_P8; do
  [ -n "${!s:-}" ] || missing="$missing $s"
done
if [ -n "$missing" ]; then
  echo "::error::Missing repository secrets:$missing (Settings → Secrets and variables → Actions)."
  exit 1
fi

clean() { printf '%s' "$1" | tr -d '[:space:]'; }
ASC_KEY_ID="$(clean "$ASC_KEY_ID")"
ASC_ISSUER_ID="$(clean "$ASC_ISSUER_ID")"
APPLE_TEAM_ID="$(clean "$APPLE_TEAM_ID")"

dir="$RUNNER_TEMP/asc"
mkdir -p "$dir"
key="$dir/AuthKey_$ASC_KEY_ID.p8"
body="$(printf '%s' "$ASC_KEY_P8" | sed -e 's/-----[A-Z ]*-----//g' | tr -d '[:space:]')"
{ echo "-----BEGIN PRIVATE KEY-----"; printf '%s' "$body" | fold -w 64; echo; echo "-----END PRIVATE KEY-----"; } > "$key"
chmod 600 "$key"
if ! openssl pkey -in "$key" -noout 2>/dev/null; then
  echo "::error::ASC_KEY_P8 is not a valid private key (${#body} base64 characters after cleanup; a real .p8 key has about 200). Paste the whole AuthKey_XXXX.p8 file again."
  exit 1
fi

{
  echo "ASC_KEY_PATH=$key"
  echo "ASC_KEY_ID=$ASC_KEY_ID"
  echo "ASC_ISSUER_ID=$ASC_ISSUER_ID"
  echo "APPLE_TEAM_ID=$APPLE_TEAM_ID"
} >> "$GITHUB_ENV"
echo "API key $ASC_KEY_ID ready."
