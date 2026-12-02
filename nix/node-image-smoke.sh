set -euo pipefail

if (( $# != 1 )); then
    echo "Usage: node-image-smoke <image>" >&2
    exit 2
fi

runtime=${CONTAINER_RUNTIME:-podman}
"$runtime" run --rm -i --pull=never --network=none --read-only \
    --cap-drop=all --security-opt=no-new-privileges \
    --tmpfs /tmp:rw,mode=1777 \
    --tmpfs /var/lib/gnostic:rw,mode=1777 \
    --entrypoint /bin/bash "$1" -s <<'SMOKE'
set -euo pipefail
gnostic --version
test "$(id -u)" -eq 65532
cfg=/var/lib/gnostic/config.json
gnostic config init --config "$cfg"
runtime_id=$(node -p 'require("/var/lib/gnostic/config.json").runtimeInstances[0].id')
gnostic config backend set "$runtime_id" command /usr/local/bin/gnostic-pk-runtime --config "$cfg"
gnostic config backend set "$runtime_id" env '{"GNOSTIC_PK_SCRIPTED":"1","GNOSTIC_PK_STATE_DIR":"/var/lib/gnostic/reference-runtime"}' --config "$cfg"
gnostic config validate --config "$cfg"
printf '%s\n' 'listener 1883 127.0.0.1' 'allow_anonymous true' 'persistence false' > /tmp/broker.conf
mosquitto -c /tmp/broker.conf > /tmp/broker.log 2>&1 &
broker_pid=$!
node_pid=
cleanup() {
    if [[ -n "$node_pid" ]]; then kill "$node_pid" 2>/dev/null || true; fi
    kill "$broker_pid" 2>/dev/null || true
}
trap cleanup EXIT
ready=false
for _ in {1..50}; do
    if mosquitto_pub -h 127.0.0.1 -t ready -m ready; then ready=true; break; fi
    sleep 0.1
done
if [[ "$ready" != true ]]; then cat /tmp/broker.log >&2; exit 1; fi
gnostic serve --config "$cfg" > /tmp/gnostic.log 2>&1 &
node_pid=$!
for _ in {1..4}; do
    if ! kill -0 "$node_pid" 2>/dev/null; then break; fi
    if timeout 12s gnostic inspect list --config "$cfg" > /tmp/discovery.log &&
        grep -F 'me.atkn.gnostic.RuntimeInstance' /tmp/discovery.log; then
        echo "Gnostic image advertised its reference Runtime."
        exit 0
    fi
done
cat /tmp/broker.log /tmp/gnostic.log /tmp/discovery.log >&2
exit 1
SMOKE
