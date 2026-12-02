#!/usr/bin/env bash
set -euo pipefail

stage=${GNOSTIC_NODE_IMAGE_STAGE:?Set by the image builder}
case "$stage" in
    /workspace/.testing/nix-node-image.*) ;;
    *) echo "Unexpected image staging directory: $stage" >&2; exit 2 ;;
esac
test -d "$stage"

products=(gnostic gnostic-pk-runtime gnostic-workspace-attach)
for product in "${products[@]}"; do
    swift build "$@" --product "$product"
done
bin_dir=$(swift build "$@" --show-bin-path)
case "$bin_dir" in
    /workspace/.build/*) ;;
    *) echo "Unexpected SwiftPM executable directory: $bin_dir" >&2; exit 1 ;;
esac
for product in "${products[@]}"; do
    install -m 0755 "$bin_dir/$product" "$stage/$product"
done
