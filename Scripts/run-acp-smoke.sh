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
swift build "${swift_flags[@]}" --product gnostic-pk-runtime
runtime_bin=$(swift build "${swift_flags[@]}" --product gnostic-pk-runtime --show-bin-path)/gnostic-pk-runtime
if [[ ! -x "$runtime_bin" ]]; then
    echo "Could not locate gnostic-pk-runtime at $runtime_bin" >&2
    exit 1
fi
swift build "${swift_flags[@]}" --build-tests

for scenario in lifecycle persistence history endpoint; do
    log=".testing/runtime-$scenario-smoke.log"
    if [[ "$scenario" == lifecycle ]]; then
        log=.testing/runtime-acp-smoke.log
    fi
    GNOSTIC_PK_RUNTIME_BINARY="$runtime_bin" \
        timeout --signal=TERM --kill-after=5s 120s node "Tests/Fixtures/PositronicRuntime/$scenario.mjs" | tee "$log"
done

run_smoke_tests() {
    local filter=$1 log=$2
    timeout --signal=TERM --kill-after=5s 120s swift test "${swift_flags[@]}" --skip-build --filter "$filter" | tee "$log"
    grep -Eq 'Test run with [1-9][0-9]* tests' "$log"
}
GNOSTIC_PK_RUNTIME_BINARY="$runtime_bin" run_smoke_tests \
    '^GnosticPositronicRuntimeTests[./]RuntimeACPSubprocessTests[./]' .testing/runtime-acp-swift-tests.log
GNOSTIC_ACP_BINARY="$bin" run_smoke_tests \
    '^GnosticCLITests[./]ACPSubprocessTests[./]' .testing/acp-smoke.log
