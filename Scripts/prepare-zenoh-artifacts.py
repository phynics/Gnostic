#!/usr/bin/env python3
"""Prepare pinned native Zenoh artifacts inside the container mount."""
import argparse
import base64
import hashlib
import json
import platform
import shutil
import urllib.request
import zipfile
from pathlib import Path


def prepare(destination: Path, sdk_only: bool) -> None:
    architecture = platform.machine()
    pins_path = Path(__file__).resolve().parents[1] / "nix" / "zenoh-artifacts.json"
    pins = json.loads(pins_path.read_text())
    if architecture not in pins["linux"]:
        raise SystemExit(f"Zenoh smoke has no Linux archive pin for {architecture}")
    version = pins["version"]
    components = ("zenoh-c",) if sdk_only else ("zenoh", "zenoh-c")
    for component in components:
        integrity = pins["linux"][architecture][component]
        archive_name = f"{component}-{version}-{architecture}-unknown-linux-gnu-standalone.zip"
        url = f"https://github.com/eclipse-zenoh/{component}/releases/download/{version}/{archive_name}"
        archive = destination / archive_name
        with urllib.request.urlopen(url, timeout=60) as response, archive.open("wb") as output:
            shutil.copyfileobj(response, output)
        with archive.open("rb") as contents:
            digest = hashlib.file_digest(contents, "sha256").digest()
        if base64.b64encode(digest).decode() != integrity.removeprefix("sha256-"):
            raise SystemExit(f"SHA-256 mismatch for {archive_name}")
        with zipfile.ZipFile(archive) as package:
            package.extractall(destination / component)
        archive.unlink()
    router = destination / "zenoh" / "zenohd"
    if not sdk_only:
        router.chmod(0o755)
    pc = destination / "zenoh-c" / "lib" / "pkgconfig" / "zenohc.pc"
    source = pc.read_text()
    prefix = "prefix=/usr/local"
    if prefix not in source:
        raise SystemExit("Unexpected prefix in zenohc.pc")
    pc.write_text(source.replace(prefix, f"prefix=/workspace/{destination}/zenoh-c", 1))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("destination", type=Path, help="Existing directory relative to the checkout root")
    parser.add_argument("--sdk-only", action="store_true")
    args = parser.parse_args()
    prepare(args.destination, args.sdk_only)
