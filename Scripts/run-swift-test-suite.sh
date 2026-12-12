#!/usr/bin/env bash

set -euo pipefail

cd /workspace
source Scripts/swift-test-partition.sh
read -r -a swift_flags <<< "${SWIFT_FLAGS:?pass the repository Swift flags}"
mkdir -p .testing

pgrep mosquitto >/dev/null 2>&1 || mosquitto -c /etc/mosquitto/gnostic.conf -d
Scripts/ensure-acp-agent-fixture.sh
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

export GNOSTIC_PK_RUNTIME_BINARY="$runtime_bin"
export GNOSTIC_ACP_AGENT_FIXTURE=/workspace/Tests/Fixtures/ACPAgent/agent.mjs
export GNOSTIC_SERVE_BINARY="$bin" GNOSTIC_CLI_BINARY="$bin" GNOSTIC_ACP_BINARY="$bin"

run_lane() {
    local log=$1
    shift
    swift test "${swift_flags[@]}" "$@" | tee "$log"
    if ! grep -Eq 'Test run with [1-9][0-9]* tests?' "$log"; then
        echo "No tests executed; see $log" >&2
        return 1
    fi
}

run_lane .testing/swift-test-parallel.log --parallel --filter "$parallel_test_filter"
run_lane .testing/swift-test.log --skip-build --no-parallel --skip "$parallel_test_filter"
