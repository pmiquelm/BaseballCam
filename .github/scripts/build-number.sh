#!/bin/bash
# Sets BUILD_NUMBER (CFBundleVersion) for later steps: the UTC time of the run as
# YYMMDD.HHMM.SS, e.g. 261129.1532.7 for 2026-11-29 15:32:07.
# TestFlight needs every upload's build number to be new and higher than the last; a timestamp
# is, whichever branch or workflow the build comes from. Leading zeros are dropped from each part.
# Shared by BaseballCam and quiosc: keep the two copies identical.
set -euo pipefail
read -r d hm s <<<"$(date -u '+%y%m%d %H%M %S')"
n="$((10#$d)).$((10#$hm)).$((10#$s))"
echo "BUILD_NUMBER=$n" >> "${GITHUB_ENV:-/dev/null}"
echo "Build number $n"
