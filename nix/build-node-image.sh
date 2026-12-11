set -euo pipefail

zenoh=false
if [[ ${1:-} == --zenoh ]]; then
    zenoh=true
    shift
fi

if (( $# < 1 || $# > 2 )) || [[ $1 != localhost/*:* ]]; then
    echo "Usage: build-node-image [--zenoh] localhost/gnostic:<tag> [output.tar]" >&2
    exit 2
fi
ref=$1
archive=${2:-}
if [[ -n "$archive" && -e "$archive" ]]; then
    echo "Archive already exists: $archive" >&2
    exit 2
fi
if [[ ! -f Package.swift || ! -x .devcontainer/image-fingerprint.sh ]]; then
    echo "Run from the root of a Gnostic checkout." >&2
    exit 2
fi

runtime=${CONTAINER_RUNTIME:-podman}
if [[ ${runtime##*/} != podman ]]; then
    echo "The Node image builder requires Podman." >&2
    exit 2
fi
mkdir -p .testing
stage=$(mktemp -d .testing/nix-node-image.XXXXXXXX)
tmp_archive=
cleanup() {
    rm -rf -- "$stage"
    if [[ -n "$tmp_archive" ]]; then rm -f -- "$tmp_archive"; fi
}
trap cleanup EXIT

base=gnostic-dev:$(./.devcontainer/image-fingerprint.sh .)
export GNOSTIC_NODE_IMAGE_STAGE="/workspace/$stage"
if [[ "$zenoh" == true ]]; then
    python3 Scripts/prepare-zenoh-artifacts.py --sdk-only "$stage"
fi
make node-image-products "CONTAINER_RUNTIME=$runtime" "IMAGE=$base"
rm -rf -- "$stage/zenoh-c"
revision=$(git rev-parse HEAD)
"$runtime" build --pull=never --network=none --tag "$ref" \
    --label "org.opencontainers.image.revision=$revision" \
    --build-arg "GNOSTIC_BASE_IMAGE=localhost/$base" \
    --file nix/Containerfile "$stage"
"$runtime" run --rm --network=none "$ref" --version

if [[ -n "$archive" ]]; then
    tmp_archive=$(mktemp -- "${archive}.XXXXXXXX")
    archive_format=docker-archive
    if [[ "$zenoh" == true ]]; then archive_format=oci-archive; fi
    "$runtime" save --format "$archive_format" -o "$tmp_archive" "$ref"
    mv -T --no-clobber -- "$tmp_archive" "$archive"
    test ! -e "$tmp_archive"
    echo "Image archive: $archive"
fi
