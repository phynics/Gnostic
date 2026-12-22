#!/usr/bin/env node

// Rewrites one phynics dependency in Package.swift to track a moving branch
// instead of its released pin. The nightly workflows call this to build and test
// Gnostic against upstream head before a release pins it. It is idempotent and
// never touches any other dependency, or the traits of the one it rewrites.
//
//   node Scripts/pin-upstream-branch.mjs <Axoloty|PositronicKit> [branch] [package.swift path]
//
// Printing the rewritten requirement makes workflow logs show the exact ref
// under test.

import { readFileSync, writeFileSync } from "node:fs";
import { resolve } from "node:path";

const upstreams = ["Axoloty", "PositronicKit"];
const [name, branch = "main", path = "Package.swift"] = process.argv.slice(2);
if (!upstreams.includes(name)) {
    console.error(`Name one of: ${upstreams.join(", ")}`);
    process.exit(2);
}

const packagePath = resolve(path);
const requirement = new RegExp(
    `(url: "https://github\\.com/phynics/${name}\\.git",\\s*)(?:exact|branch|revision): "[^"]+"`
);
const swiftPackage = readFileSync(packagePath, "utf8");
if (!requirement.test(swiftPackage)) {
    console.error(`${packagePath}: no ${name} dependency to rewrite`);
    process.exit(1);
}

const rewritten = swiftPackage.replace(requirement, (_, prefix) => `${prefix}branch: "${branch}"`);
if (rewritten !== swiftPackage) writeFileSync(packagePath, rewritten);
console.log(`${name}: branch "${branch}"`);
