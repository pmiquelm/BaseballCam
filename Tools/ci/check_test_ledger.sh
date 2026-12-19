#!/bin/bash
# Fails when the detection code (BaseballCam/Director/) has no recorded bench run in docs/TestResults.md,
# or when that run is worse than the one before it (main's code; Tools/ci/check_ledger_regression.py).
# Fix: on a Mac with the clips, run Tools/Bench/run.sh and commit docs/TestResults.md. See Tools/Bench/README.md.
cd "$(dirname "$0")/../.."
fp=$(git rev-parse HEAD:BaseballCam/Director | cut -c1-10)
if grep -q "| \`$fp\` |" docs/TestResults.md; then
  echo "Detection code $fp has a bench run in docs/TestResults.md."
  # ...and it may not be worse than main's (see check_ledger_regression.py).
  python3 Tools/ci/check_ledger_regression.py "$fp" || exit 1
else
  echo "::error::Detection code changed (fingerprint $fp) but docs/TestResults.md has no bench run for it. Run Tools/Bench/run.sh on a Mac and commit docs/TestResults.md."
  exit 1
fi
