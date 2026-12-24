#!/usr/bin/env bash

set -euo pipefail

cd /workspace
read -r -a swift_flags <<< "${SWIFT_FLAGS:?pass the repository Swift flags}"
mkdir -p .testing
pgrep mosquitto >/dev/null 2>&1 || mosquitto -c /etc/mosquitto/gnostic.conf -d

bin=$(cat .build/gnostic-bin-path)
if [[ ! -x "$bin" ]]; then
    echo "Could not locate built gnostic executable at $bin" >&2
    exit 1
fi
swift build "${swift_flags[@]}" --build-tests

run_smoke_tests() {
    local filter=$1 log=$2
    timeout --signal=TERM --kill-after=5s 120s swift test "${swift_flags[@]}" --skip-build --filter "$filter" | tee "$log"
    grep -Eq 'Test run with [1-9][0-9]* tests' "$log"
}
GNOSTIC_ACP_BINARY="$bin" run_smoke_tests \
    '^GnosticCLITests[./]ACPSubprocessTests[./]' .testing/acp-smoke.log
