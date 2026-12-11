#!/usr/bin/env bash
# Ensure Tests/Fixtures/ACPAgent dependencies match package-lock.json, skipping
# `npm ci` when node_modules/.package-lock.json already matches.

set -euo pipefail

cache_dir=${1:-${NPM_CACHE_DIR:-.build/npm-cache}}
fixture_dir="Tests/Fixtures/ACPAgent"
package_lock="$fixture_dir/package-lock.json"
installed_lock="$fixture_dir/node_modules/.package-lock.json"

lockfiles_match() {
    [ -d "$fixture_dir/node_modules" ] && [ -f "$package_lock" ] && [ -f "$installed_lock" ] || return 1
    if cmp -s "$package_lock" "$installed_lock"; then
        return 0
    fi
    command -v node >/dev/null 2>&1 || return 1
    node - "$package_lock" "$installed_lock" <<'NODE'
const fs = require("node:fs");

function deepEqual(left, right) {
  if (Object.is(left, right)) return true;
  if (left === null || right === null || typeof left !== "object" || typeof right !== "object") {
    return false;
  }
  if (Array.isArray(left) !== Array.isArray(right)) return false;
  if (Array.isArray(left)) {
    return left.length === right.length && left.every((value, index) => deepEqual(value, right[index]));
  }
  const leftKeys = Object.keys(left);
  const rightKeys = Object.keys(right);
  if (leftKeys.length !== rightKeys.length) return false;
  return leftKeys.every(
    (key) => Object.prototype.hasOwnProperty.call(right, key) && deepEqual(left[key], right[key])
  );
}

try {
  const [packageLockPath, installedLockPath] = process.argv.slice(2);
  const expected = JSON.parse(fs.readFileSync(packageLockPath, "utf8"));
  const actual = JSON.parse(fs.readFileSync(installedLockPath, "utf8"));
  // npm writes node_modules/.package-lock.json without the root "" entry in packages.
  if (expected && typeof expected === "object" && expected.packages && Object.prototype.hasOwnProperty.call(expected.packages, "")) {
    delete expected.packages[""];
  }
  process.exit(deepEqual(expected, actual) ? 0 : 1);
} catch {
  process.exit(1);
}
NODE
}

if lockfiles_match; then
    exit 0
fi

npm ci --prefix "$fixture_dir" --cache "$cache_dir"
