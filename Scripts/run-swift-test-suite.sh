#!/usr/bin/env bash

set -euo pipefail

cd /workspace
read -r -a swift_flags <<< "${SWIFT_FLAGS:?pass the repository Swift flags}"
mkdir -p .testing

pgrep mosquitto >/dev/null 2>&1 || mosquitto -c /etc/mosquitto/gnostic.conf -d
Scripts/ensure-acp-agent-fixture.sh
bin=$(cat .build/gnostic-bin-path)
if [[ ! -x "$bin" ]]; then
    echo "Could not locate built gnostic executable at $bin" >&2
    exit 1
fi

export GNOSTIC_ACP_AGENT_FIXTURE=/workspace/Tests/Fixtures/ACPAgent/agent.mjs
export GNOSTIC_SERVE_BINARY="$bin" GNOSTIC_CLI_BINARY="$bin" GNOSTIC_ACP_BINARY="$bin"

# Broker and Runtime fixtures are shared, so the tests run one after another.
log=.testing/swift-test.log
swift test "${swift_flags[@]}" --no-parallel | tee "$log"
if ! grep -Eq 'Test run with [1-9][0-9]* tests?' "$log"; then
    echo "No tests executed; see $log" >&2
    exit 1
fi
