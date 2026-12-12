#!/usr/bin/env bash
# Keep the ACP fixture installed from its committed manifest and lockfile.

set -euo pipefail

cache_dir=${1:-${NPM_CACHE_DIR:-.build/npm-cache}}
fixture_dir="Tests/Fixtures/ACPAgent"

installation_matches() {
    node - "$fixture_dir" <<'NODE'
const fs = require("node:fs");
const { join } = require("node:path");
const { isDeepStrictEqual } = require("node:util");
const dir = process.argv[2];
const readJson = (path) => JSON.parse(fs.readFileSync(join(dir, path), "utf8"));

try {
  const manifest = readJson("package.json");
  const expected = readJson("package-lock.json");
  const actual = readJson("node_modules/.package-lock.json");
  const root = expected.packages[""];
  for (const field of ["dependencies", "devDependencies", "optionalDependencies", "peerDependencies"]) {
    if (!isDeepStrictEqual(manifest[field] ?? {}, root[field] ?? {})) process.exit(1);
  }
  // npm omits the root package in the hidden installation lockfile.
  delete expected.packages[""];
  delete actual.packages[""];
  if (!isDeepStrictEqual(expected, actual)) process.exit(1);
  for (const [path, pkg] of Object.entries(expected.packages)) {
    if (readJson(join(path, "package.json")).version !== pkg.version) process.exit(1);
  }
} catch {
  process.exit(1);
}
NODE
}

if ! installation_matches; then
    npm ci --prefix "$fixture_dir" --cache "$cache_dir"
fi
