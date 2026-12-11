#!/usr/bin/env bash
set -euo pipefail
run=${GNOSTIC_ZENOH_SMOKE_DIR:?Set the prepared smoke directory}
sdk="$run/zenoh-c"
export PKG_CONFIG_PATH="$sdk/lib/pkgconfig"
export LD_LIBRARY_PATH="$sdk/lib"
version=$(node -p 'require("./nix/zenoh-artifacts.json").version')
pkg-config --modversion zenohc | grep -Fx "$version"
port=$(node -e 'const server = require("node:net").createServer(); server.listen(0, "127.0.0.1", () => { console.log(server.address().port); server.close() })')
restart_port=$(node -e 'const server = require("node:net").createServer(); server.listen(0, "127.0.0.1", () => { console.log(server.address().port); server.close() })')
export GNOSTIC_TEST_ZENOH_RESTART_PORT="$restart_port"
export GNOSTIC_TEST_ZENOHD="$run/zenoh/zenohd"
export GNOSTIC_TEST_ZENOH_PORT="$port"
endpoint="tcp/127.0.0.1:$port"
"$run/zenoh/zenohd" -l "$endpoint" > .testing/gnostic-zenoh-router.log 2>&1 &
router=$!
trap 'kill "$router" 2>/dev/null || true; wait "$router" 2>/dev/null || true' EXIT
for _ in {1..50}; do
    if ( : > "/dev/tcp/127.0.0.1/$port" ) 2>/dev/null; then break; fi
    kill -0 "$router"
    sleep .1
done
( : > "/dev/tcp/127.0.0.1/$port" )
swift_flags=("$@" --traits Zenoh)
swift build "${swift_flags[@]}" --product gnostic
export GNOSTIC_TEST_ZENOH_SERVE="$(swift build "${swift_flags[@]}" --show-bin-path)/gnostic"
swift test "${swift_flags[@]}" --no-parallel \
    --filter ZenohCompatibilityTests 2>&1 | tee .testing/zenoh-smoke.log
grep -Eq 'Test run with [1-9][0-9]* tests?.*passed' .testing/zenoh-smoke.log
