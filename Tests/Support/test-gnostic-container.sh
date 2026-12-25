#!/bin/sh

# Fake-runtime harness for Scripts/gnostic-container.sh. It needs no container
# runtime, no image, and no built binary, so it runs in seconds on the host or
# inside the development container.

set -eu

root_dir=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
wrapper="$root_dir/Scripts/gnostic-container.sh"
fixture_dir=$(mktemp -d)

cleanup() {
    rm -rf "$fixture_dir"
}
trap cleanup EXIT INT TERM

failures=0

fail() {
    echo "FAIL: $1" >&2
    failures=$((failures + 1))
}

run_capture() {
    output_file=$1
    shift
    run_status=0
    "$@" >"$output_file" 2>&1 || run_status=$?
}

assert_status() {
    expected=$1
    actual=$2
    name=$3
    [ "$actual" = "$expected" ] || fail "$name (expected status $expected, got $actual)"
}

assert_contains() {
    needle=$1
    file=$2
    name=$3
    if [ ! -f "$file" ]; then
        fail "$name (missing output file)"
        return
    fi
    grep -F --quiet -- "$needle" "$file" || fail "$name (missing: $needle)"
}

assert_env_flag() {
    name=$1
    file=$2
    label=$3
    if [ ! -f "$file" ]; then
        fail "$label (runtime did not record arguments)"
        return
    fi
    count=$(awk -v name="$name" '
        previous == "-e" && $0 == name { count++ }
        { previous = $0 }
        END { print count + 0 }
    ' "$file")
    [ "$count" = "1" ] || fail "$label (expected one -e $name, got $count)"
}

assert_no_env_flag() {
    name=$1
    file=$2
    label=$3
    if [ ! -f "$file" ]; then
        fail "$label (runtime did not record arguments)"
        return
    fi
    count=$(awk -v name="$name" '
        previous == "-e" && $0 == name { count++ }
        { previous = $0 }
        END { print count + 0 }
    ' "$file")
    [ "$count" = "0" ] || fail "$label (unexpected -e $name)"
}

make_fake_runtime() {
    runtime=$1
    cat >"$runtime" <<'EOF'
#!/bin/sh
printf '%s\n' "$@" >"$FAKE_RUNTIME_ARGUMENTS"
{
    printf 'GNOSTIC_CONFIG=%s\n' "${GNOSTIC_CONFIG-}"
    printf 'GNOSTIC_HOST=%s\n' "${GNOSTIC_HOST-}"
    printf 'GNOSTIC_STATE_HOME=%s\n' "${GNOSTIC_STATE_HOME-}"
} >"$FAKE_RUNTIME_ENVIRONMENT"
exit 0
EOF
    chmod +x "$runtime"
}

make_build() {
    build_dir=$1
    revision=$2
    mkdir -p "$build_dir/bin"
    printf '#!/bin/sh\nexit 0\n' >"$build_dir/bin/gnostic"
    chmod +x "$build_dir/bin/gnostic"
    printf '%s\n' /workspace/.build/bin/gnostic >"$build_dir/gnostic-bin-path"
    printf '%s\n' "$revision" >"$build_dir/gnostic-build-revision"
}

head_revision=$(git -C "$root_dir" rev-parse HEAD 2>/dev/null || true)

home="$fixture_dir/home"
mkdir -p "$home/.gnostic" "$home/.local/state/gnostic"
: >"$home/.gnostic/config.json"

test_wrapper_forwards_environment() {
    runtime="$fixture_dir/runtime-forwards"
    arguments="$fixture_dir/forwards-arguments"
    environment="$fixture_dir/forwards-environment"
    build_dir="$fixture_dir/forwards-build"
    output="$fixture_dir/forwards.out"
    make_fake_runtime "$runtime"
    make_build "$build_dir" "$head_revision"

    run_capture "$output" env \
        HOME="$home" \
        CONTAINER_RUNTIME="$runtime" \
        GNOSTIC_BUILD_ROOT="$build_dir" \
        FAKE_RUNTIME_ARGUMENTS="$arguments" \
        FAKE_RUNTIME_ENVIRONMENT="$environment" \
        GNOSTIC_HOST=127.0.0.9 \
        GNOSTIC_PORT=1999 \
        GNOSTIC_NAMESPACE=fixture-ns \
        GNOSTIC_CONFIG="$home/.gnostic/config.json" \
        GNOSTIC_STATE_HOME="$home/.local/state/gnostic" \
        GNOSTIC_MQTT_USERNAME=fixture-user \
        GNOSTIC_TRANSPORT=mqtt \
        GNOSTIC_MQTT_HOST= \
        "$wrapper" acp profiles --json
    assert_status 0 "$run_status" "wrapper environment invocation"
    assert_contains "--init" "$arguments" "forward termination to the CLI through an init process"

    for name in GNOSTIC_HOST GNOSTIC_PORT GNOSTIC_NAMESPACE GNOSTIC_CONFIG GNOSTIC_STATE_HOME GNOSTIC_MQTT_USERNAME GNOSTIC_TRANSPORT; do
        assert_env_flag "$name" "$arguments" "forward $name"
    done
    assert_no_env_flag GNOSTIC_MQTT_HOST "$arguments" "skip empty GNOSTIC_MQTT_HOST"
    assert_contains "GNOSTIC_HOST=127.0.0.9" "$environment" "GNOSTIC_HOST reaches the runtime"
    assert_contains "GNOSTIC_CONFIG=/root/.gnostic/config.json" "$environment" "GNOSTIC_CONFIG host path is remapped"
    assert_contains "GNOSTIC_STATE_HOME=/root/.local/state/gnostic" "$environment" "GNOSTIC_STATE_HOME host path is remapped"
}

test_wrapper_mounts_a_fresh_config_directory() {
    runtime="$fixture_dir/runtime-fresh"
    arguments="$fixture_dir/fresh-arguments"
    environment="$fixture_dir/fresh-environment"
    build_dir="$fixture_dir/fresh-build"
    output="$fixture_dir/fresh.out"
    fresh_home="$fixture_dir/fresh-home"
    mkdir -p "$fresh_home"
    make_fake_runtime "$runtime"
    make_build "$build_dir" "$head_revision"

    run_capture "$output" env \
        HOME="$fresh_home" \
        CONTAINER_RUNTIME="$runtime" \
        GNOSTIC_BUILD_ROOT="$build_dir" \
        FAKE_RUNTIME_ARGUMENTS="$arguments" \
        FAKE_RUNTIME_ENVIRONMENT="$environment" \
        GNOSTIC_CONFIG="$fresh_home/.gnostic/config.json" \
        "$wrapper" config init
    assert_status 0 "$run_status" "fresh host wrapper invocation"
    assert_contains "$fresh_home/.gnostic:/root/.gnostic" "$arguments" "fresh config directory is mounted"
    [ -d "$fresh_home/.gnostic" ] || fail "wrapper creates the host config directory"
}

test_wrapper_rejects_parent_directory_escapes() {
    runtime="$fixture_dir/runtime-escape"
    arguments="$fixture_dir/escape-arguments"
    environment="$fixture_dir/escape-environment"
    build_dir="$fixture_dir/escape-build"
    output="$fixture_dir/escape-config.out"
    make_fake_runtime "$runtime"
    make_build "$build_dir" "$head_revision"

    run_capture "$output" env \
        HOME="$home" \
        CONTAINER_RUNTIME="$runtime" \
        GNOSTIC_BUILD_ROOT="$build_dir" \
        FAKE_RUNTIME_ARGUMENTS="$arguments" \
        FAKE_RUNTIME_ENVIRONMENT="$environment" \
        GNOSTIC_CONFIG="$home/.gnostic/../escape.json" \
        "$wrapper" config show
    assert_status 2 "$run_status" "GNOSTIC_CONFIG parent escape is rejected"
    assert_contains "GNOSTIC_CONFIG" "$output" "GNOSTIC_CONFIG parent escape diagnostic names the variable"
    [ ! -f "$arguments" ] || fail "GNOSTIC_CONFIG parent escape does not start the container"

    state_output="$fixture_dir/escape-state.out"
    run_capture "$state_output" env \
        HOME="$home" \
        CONTAINER_RUNTIME="$runtime" \
        GNOSTIC_BUILD_ROOT="$build_dir" \
        FAKE_RUNTIME_ARGUMENTS="$arguments" \
        FAKE_RUNTIME_ENVIRONMENT="$environment" \
        GNOSTIC_STATE_HOME="$home/.local/state/gnostic/../escape" \
        "$wrapper" acp
    assert_status 2 "$run_status" "GNOSTIC_STATE_HOME parent escape is rejected"
    assert_contains "GNOSTIC_STATE_HOME" "$state_output" "GNOSTIC_STATE_HOME parent escape diagnostic names the variable"
    [ ! -f "$arguments" ] || fail "GNOSTIC_STATE_HOME parent escape does not start the container"
}

test_wrapper_rejects_config_outside_mounts() {
    runtime="$fixture_dir/runtime-config"
    arguments="$fixture_dir/config-arguments"
    environment="$fixture_dir/config-environment"
    build_dir="$fixture_dir/config-build"
    output="$fixture_dir/config.out"
    make_fake_runtime "$runtime"
    make_build "$build_dir" "$head_revision"

    run_capture "$output" env \
        HOME="$home" \
        CONTAINER_RUNTIME="$runtime" \
        GNOSTIC_BUILD_ROOT="$build_dir" \
        FAKE_RUNTIME_ARGUMENTS="$arguments" \
        FAKE_RUNTIME_ENVIRONMENT="$environment" \
        GNOSTIC_CONFIG="$fixture_dir/outside/config.json" \
        "$wrapper" config show
    assert_status 2 "$run_status" "outside GNOSTIC_CONFIG is rejected"
    assert_contains "GNOSTIC_CONFIG" "$output" "outside GNOSTIC_CONFIG diagnostic names the variable"
    assert_contains "outside" "$output" "outside GNOSTIC_CONFIG diagnostic explains the path"
    [ ! -f "$arguments" ] || fail "outside GNOSTIC_CONFIG does not start the container"
}

test_wrapper_rejects_state_home_outside_mounts() {
    runtime="$fixture_dir/runtime-state"
    arguments="$fixture_dir/state-arguments"
    environment="$fixture_dir/state-environment"
    build_dir="$fixture_dir/state-build"
    output="$fixture_dir/state.out"
    make_fake_runtime "$runtime"
    make_build "$build_dir" "$head_revision"

    run_capture "$output" env \
        HOME="$home" \
        CONTAINER_RUNTIME="$runtime" \
        GNOSTIC_BUILD_ROOT="$build_dir" \
        FAKE_RUNTIME_ARGUMENTS="$arguments" \
        FAKE_RUNTIME_ENVIRONMENT="$environment" \
        GNOSTIC_STATE_HOME="$fixture_dir/outside/state" \
        "$wrapper" acp
    assert_status 2 "$run_status" "outside GNOSTIC_STATE_HOME is rejected"
    assert_contains "GNOSTIC_STATE_HOME" "$output" "outside GNOSTIC_STATE_HOME diagnostic names the variable"
    [ ! -f "$arguments" ] || fail "outside GNOSTIC_STATE_HOME does not start the container"
}

test_wrapper_reports_build_identity() {
    runtime="$fixture_dir/runtime-info"
    arguments="$fixture_dir/info-arguments"
    environment="$fixture_dir/info-environment"
    build_dir="$fixture_dir/info-build"
    output="$fixture_dir/info.out"
    make_fake_runtime "$runtime"
    make_build "$build_dir" "$head_revision"

    run_capture "$output" env \
        HOME="$home" \
        CONTAINER_RUNTIME="$runtime" \
        GNOSTIC_BUILD_ROOT="$build_dir" \
        FAKE_RUNTIME_ARGUMENTS="$arguments" \
        FAKE_RUNTIME_ENVIRONMENT="$environment" \
        "$wrapper" --wrapper-info
    assert_status 0 "$run_status" "wrapper info invocation"
    assert_contains "build-root $build_dir" "$output" "wrapper info reports the build root"
    assert_contains "build-revision $head_revision" "$output" "wrapper info reports the build revision"
    [ ! -f "$arguments" ] || fail "wrapper info does not start the container"
}

test_wrapper_warns_when_build_revision_differs() {
    runtime="$fixture_dir/runtime-warn"
    arguments="$fixture_dir/warn-arguments"
    environment="$fixture_dir/warn-environment"
    build_dir="$fixture_dir/warn-build"
    output="$fixture_dir/warn.out"
    make_fake_runtime "$runtime"
    make_build "$build_dir" "0000000000000000000000000000000000000000"

    run_capture "$output" env \
        HOME="$home" \
        CONTAINER_RUNTIME="$runtime" \
        GNOSTIC_BUILD_ROOT="$build_dir" \
        FAKE_RUNTIME_ARGUMENTS="$arguments" \
        FAKE_RUNTIME_ENVIRONMENT="$environment" \
        "$wrapper" --help
    assert_status 0 "$run_status" "stale build still runs"
    assert_contains "warning:" "$output" "stale build warning"
}

test_wrapper_requires_a_build() {
    runtime="$fixture_dir/runtime-missing"
    arguments="$fixture_dir/missing-arguments"
    environment="$fixture_dir/missing-environment"
    build_dir="$fixture_dir/missing-build"
    output="$fixture_dir/missing.out"
    make_fake_runtime "$runtime"
    mkdir -p "$build_dir"

    run_capture "$output" env \
        HOME="$home" \
        CONTAINER_RUNTIME="$runtime" \
        GNOSTIC_BUILD_ROOT="$build_dir" \
        FAKE_RUNTIME_ARGUMENTS="$arguments" \
        FAKE_RUNTIME_ENVIRONMENT="$environment" \
        "$wrapper" --help
    assert_status 2 "$run_status" "missing build fails"
    assert_contains "is not built" "$output" "missing build diagnostic"
    [ ! -f "$arguments" ] || fail "missing build does not start the container"
}

test_wrapper_rejects_build_metadata_path_escape() {
    runtime="$fixture_dir/runtime-escape-metadata"
    arguments="$fixture_dir/escape-metadata-arguments"
    environment="$fixture_dir/escape-metadata-environment"
    build_dir="$fixture_dir/escape-metadata-build"
    output="$fixture_dir/escape-metadata.out"
    make_fake_runtime "$runtime"
    mkdir -p "$build_dir"
    printf '%s\n' /workspace/.build/../../etc/passwd >"$build_dir/gnostic-bin-path"
    printf '%s\n' "$head_revision" >"$build_dir/gnostic-build-revision"

    run_capture "$output" env \
        HOME="$home" \
        CONTAINER_RUNTIME="$runtime" \
        GNOSTIC_BUILD_ROOT="$build_dir" \
        FAKE_RUNTIME_ARGUMENTS="$arguments" \
        FAKE_RUNTIME_ENVIRONMENT="$environment" \
        "$wrapper" --help
    assert_status 2 "$run_status" "path-escaping executable metadata is rejected"
    assert_contains "build metadata is missing or invalid" "$output" "invalid executable metadata has a diagnostic"
    [ ! -f "$arguments" ] || fail "invalid executable metadata does not start the container"
}

test_wrapper_forwards_environment
test_wrapper_mounts_a_fresh_config_directory
test_wrapper_rejects_parent_directory_escapes
test_wrapper_rejects_config_outside_mounts
test_wrapper_rejects_state_home_outside_mounts
test_wrapper_reports_build_identity
test_wrapper_warns_when_build_revision_differs
test_wrapper_requires_a_build
test_wrapper_rejects_build_metadata_path_escape

if [ "$failures" -gt 0 ]; then
    echo "$failures wrapper harness test(s) failed" >&2
    exit 1
fi

echo "wrapper harness tests passed"

# Opt in after make build on a host with Podman or Docker. Keep stdin open
# so only SIGTERM can end the ACP process. Use a unique container name for
# readiness checks and cleanup, even when signal forwarding regresses.
if [ "${GNOSTIC_TEST_CONTAINER_SIGNALS:-0}" = 1 ]; then
    export TEST_RUNTIME="${CONTAINER_RUNTIME:-podman}" TEST_HOME="$HOME"
    export TEST_CONTAINER="gnostic-signal-${fixture_dir##*/}"
    cat >"$fixture_dir/run-named" <<'EOF'
#!/bin/sh
set -eu
test "$1" = run
shift
export HOME="$TEST_HOME"
exec "$TEST_RUNTIME" run --name "$TEST_CONTAINER" "$@"
EOF
    chmod +x "$fixture_dir/run-named"
    mkfifo "$fixture_dir/stdin"
    exec 3<>"$fixture_dir/stdin"
    mkdir -p "$fixture_dir/live"
    HOME="$fixture_dir/live" CONTAINER_RUNTIME="$fixture_dir/run-named" \
        "$wrapper" acp --runtime 00000000-0000-4000-8000-000000000001 <&3 &
    pid=$!
    trap '"$TEST_RUNTIME" rm -f "$TEST_CONTAINER" >/dev/null 2>&1 || true; cleanup' EXIT
    for attempt in $(seq 1 100); do
        if "$TEST_RUNTIME" exec "$TEST_CONTAINER" pgrep -x gnostic >/dev/null 2>&1; then break; fi
        kill -0 "$pid" || exit 1
        sleep 0.1
    done
    "$TEST_RUNTIME" exec "$TEST_CONTAINER" pgrep -x gnostic >/dev/null
    kill -TERM "$pid"
    for attempt in $(seq 1 50); do
        kill -0 "$pid" 2>/dev/null || break
        sleep 0.1
    done
    if kill -0 "$pid" 2>/dev/null; then
        echo "wrapped ACP did not exit within five seconds of SIGTERM" >&2
        exit 1
    fi
    wait "$pid" || test "$?" -eq 143
    remaining=$("$TEST_RUNTIME" ps -aq --filter "name=$TEST_CONTAINER")
    test -z "$remaining"
    trap cleanup EXIT
    echo "wrapped ACP exited on SIGTERM and its container was removed"
fi
