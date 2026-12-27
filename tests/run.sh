#!/bin/bash
# All host-side code here is offline. Network fixtures create new kernel namespaces.
set -euo pipefail
cd "$(dirname "$0")/.."
export UCODE=${UCODE:-ucode}
node --test tests/luci*.test.mjs
for test in config election executor network; do
    "$UCODE" "tests/$test.uc"
done
tests/transport.sh
if [ "$#" -gt 0 ]; then
    timeout 50 tests/runner-netns.sh "$1"
    timeout 70 tests/network-netns.sh "$1"
fi
