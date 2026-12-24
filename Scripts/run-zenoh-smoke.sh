#!/usr/bin/env bash
# Runs the Zenoh suite against a real router. FILTER selects other tests. The
# integration suites also support Zenoh, but Axoloty 1.3.0 loses messages in a
# burst (phynics/axoloty#1255). Add them here with the release that fixes it:
# EventBurstTests|TwoNodeMQTTIntegrationTests|ACPPromptSizeTests|
# ACPUpdateTextBoundTests|TimelineHistoryConsumerTests|ClientProjectChoiceTests
set -euo pipefail
cd "$(dirname -- "${BASH_SOURCE[0]}")/.."
mkdir -p .testing
version=$(node -p 'require("./nix/zenoh-artifacts.json").version')
pkg-config --modversion zenohc | grep -Fx "$version"
free_port() {
    node -e 'const server = require("node:net").createServer(); server.listen(0, "127.0.0.1", () => { console.log(server.address().port); server.close() })'
}
port=$(free_port)
GNOSTIC_TEST_ZENOH_RESTART_PORT=$(free_port)
GNOSTIC_TEST_ZENOHD=$(command -v zenohd)
export GNOSTIC_TEST_ZENOH_RESTART_PORT GNOSTIC_TEST_ZENOHD
export GNOSTIC_TEST_ZENOH_PORT="$port"
export GNOSTIC_TEST_TRANSPORT=zenoh
zenohd -l "tcp/127.0.0.1:$port" --no-multicast-scouting > .testing/gnostic-zenoh-router.log 2>&1 &
router=$!
trap 'kill "$router" 2>/dev/null || true; wait "$router" 2>/dev/null || true' EXIT
for _ in {1..50}; do
    if ( : > "/dev/tcp/127.0.0.1/$port" ) 2>/dev/null; then break; fi
    kill -0 "$router"
    sleep .1
done
( : > "/dev/tcp/127.0.0.1/$port" )
FILTER=${FILTER:-ZenohCompatibilityTests}
export FILTER TEST_SETUP=integration
Scripts/run-focused-tests.sh
