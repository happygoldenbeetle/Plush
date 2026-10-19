#!/usr/bin/env bash
# Compiles Velvet without publishing (quick error check). Use publish.sh to ship a build.
export PATH="/opt/swift/usr/bin:$PATH"
cd "$(dirname "$0")"
xtool dev build 2>&1 | grep -vE '^\[[0-9]+ / [0-9]+\]'
exit "${PIPESTATUS[0]}"
