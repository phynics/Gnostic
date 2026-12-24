#!/usr/bin/env bash

# Installs the pinned Zenoh C SDK and router into PREFIX (/usr/local).
# Usage: install-zenoh.sh PINS_JSON
# The development image runs this. Linux only: the pins name Linux archives.
set -euo pipefail

pins=${1:?Pass the path of nix/zenoh-artifacts.json}
prefix=${PREFIX:-/usr/local}
architecture=$(uname -m)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

version=$(node -p 'require(process.argv[1]).version' "$pins")
for component in zenoh zenoh-c; do
    integrity=$(node -p '(require(process.argv[1]).linux[process.argv[2]] ?? {})[process.argv[3]] ?? ""' \
        "$pins" "$architecture" "$component")
    if [[ -z "$integrity" ]]; then
        echo "Zenoh has no Linux archive pin for $component on $architecture" >&2
        exit 1
    fi
    archive="$component-$version-$architecture-unknown-linux-gnu-standalone.zip"
    curl --fail --location --silent --show-error --output "$work/$archive" \
        "https://github.com/eclipse-zenoh/$component/releases/download/$version/$archive"
    digest=$(openssl dgst -sha256 -binary "$work/$archive" | base64)
    if [[ "sha256-$digest" != "$integrity" ]]; then
        echo "SHA-256 mismatch for $archive" >&2
        exit 1
    fi
    mkdir "$work/$component"
    unzip -q "$work/$archive" -d "$work/$component"
done

install -D -m 0755 "$work/zenoh/zenohd" "$prefix/bin/zenohd"
mkdir -p "$prefix/include" "$prefix/lib/pkgconfig"
cp -R "$work/zenoh-c/include/." "$prefix/include/"
install -m 0755 "$work/zenoh-c/lib/libzenohc.so" "$prefix/lib/libzenohc.so"
sed "s|^prefix=.*|prefix=$prefix|" "$work/zenoh-c/lib/pkgconfig/zenohc.pc" > "$prefix/lib/pkgconfig/zenohc.pc"
if [[ "$prefix" == /usr/local ]]; then ldconfig; fi
[[ "$(PKG_CONFIG_PATH="$prefix/lib/pkgconfig" pkg-config --modversion zenohc)" == "$version" ]]
