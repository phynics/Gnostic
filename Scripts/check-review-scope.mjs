#!/usr/bin/env node

import assert from "node:assert/strict";
import { appendFileSync, readFileSync } from "node:fs";

const reviewPaths = [
  /^(Package\.(swift|resolved)|flake\.lock)$/,
  /^Documentation\/(Architecture|Compatibility\/API)\//,
  /^Sources\/.*\/Persistence\//,
  /^Sources\/GnosticEventLog\//,
  /^Sources\/GnosticCore\/Manifest\//,
  /^Sources\/GnosticCore\/Runtime\/(?:Ascendant)?Turn(UpdateStore|Coordinator)\.swift$/,
  /^Sources\/GnosticACPFrontend\/ACPSessionRegistry\.swift$/,
  /^Sources\/GnosticCLI\/Config\/(CLIConfigurationStore|ProjectFolderValidation)\.swift$/,
];

function reviewRequiredPaths(files) {
  return [...new Set(files.flatMap(({ filename, previous_filename }) =>
    [filename, previous_filename].filter((path) => path && reviewPaths.some((rule) => rule.test(path)))
  ))].sort();
}

async function pullRequestFiles({ repository, number, token, fetchPage = fetch }) {
  const files = [];
  // GitHub's endpoint returns at most 3,000 changed files.
  for (let page = 1; page <= 30; page++) {
    const result = await fetchPage(
      `https://api.github.com/repos/${repository}/pulls/${number}/files?per_page=100&page=${page}`,
      { headers: { Accept: "application/vnd.github+json", Authorization: `Bearer ${token}` } },
    );
    if (!result.ok) throw new Error(`Could not read PR files: HTTP ${result.status}`);
    const pageFiles = await result.json();
    if (!Array.isArray(pageFiles)) throw new Error("GitHub did not return a PR file list");
    files.push(...pageFiles);
    if (pageFiles.length < 100) return { files, incomplete: false };
  }
  return { files, incomplete: true };
}

if (process.argv[2] === "--self-test") {
  assert.deepEqual(reviewRequiredPaths([
    { filename: "README.md" },
    { filename: "Package.swift" },
    { filename: "Sources/New/Timeline.swift", previous_filename: "Sources/GnosticCore/Persistence/TimelineJournal.swift" },
    { filename: "Documentation/Compatibility/API/GnosticClient.swiftinterface" },
    { filename: "Documentation/Architecture/ADRs/0021.md" },
    { filename: "Package.resolved" },
  ]), [
    "Documentation/Architecture/ADRs/0021.md",
    "Documentation/Compatibility/API/GnosticClient.swiftinterface",
    "Package.resolved",
    "Package.swift",
    "Sources/GnosticCore/Persistence/TimelineJournal.swift",
  ]);
  for (const filename of [
    "Sources/GnosticACPFrontend/ACPSessionRegistry.swift",
    "Sources/GnosticCLI/Config/CLIConfigurationStore.swift",
    "Sources/GnosticCLI/Config/ProjectFolderValidation.swift",
    "Sources/GnosticCore/Manifest/NodeManifest.swift",
    "Sources/GnosticEventLog/AppendOnlyEventLog.swift",
    "Sources/GnosticEventLog/DurableReplayJournal.swift",
    "flake.lock",
  ]) {
    assert.deepEqual(reviewRequiredPaths([{ filename }]), [filename]);
  }
  // A move and a later edit to either Turn file both need review.
  for (const stem of ["TurnUpdateStore", "TurnCoordinator"]) {
    const filename = `Sources/GnosticCore/Runtime/${stem}.swift`;
    const previous_filename = `Sources/GnosticCore/Runtime/Ascendant${stem}.swift`;
    assert.deepEqual(reviewRequiredPaths([{ filename }]), [filename]);
    assert.deepEqual(reviewRequiredPaths([{ filename, previous_filename }]), [previous_filename, filename]);
  }
  const response = (paths) => ({ ok: true, json: async () => paths });
  const pages = [
    response(Array.from({ length: 100 }, () => ({ filename: "README.md" }))),
    response([{ filename: "Package.swift" }]),
  ];
  const options = { repository: "phynics/Gnostic", number: 1, token: "fixture" };
  const result = await pullRequestFiles({ ...options, fetchPage: async () => pages.shift() });
  assert.equal(result.incomplete, false);
  assert.deepEqual(reviewRequiredPaths(result.files), ["Package.swift"]);
  assert.equal((await pullRequestFiles({
    ...options,
    fetchPage: async () => response(Array.from({ length: 100 }, () => ({ filename: "README.md" }))),
  })).incomplete, true);
  await assert.rejects(pullRequestFiles({
    ...options, fetchPage: async () => ({ ok: false, status: 403 }),
  }), /HTTP 403/);
  console.log("Review scope self-tests passed");
} else {
  const { GITHUB_EVENT_PATH: eventPath, GITHUB_REPOSITORY: repository, GH_TOKEN: token } = process.env;
  const { number } = JSON.parse(readFileSync(eventPath, "utf8"));
  if (!/^[\w.-]+\/[\w.-]+$/.test(repository ?? "") || !Number.isSafeInteger(number) || number <= 0 || !token) {
    throw new Error("Review scope needs a pull request number, repository, and read token");
  }
  const { files, incomplete } = await pullRequestFiles({ repository, number, token });
  const paths = reviewRequiredPaths(files);
  const summary = paths.length || incomplete
    ? "Independent review required. Record evidence and owner approval per AGENTS.md."
    : "The path check did not flag this PR. Apply the review criteria in AGENTS.md.";
  const report = [
    summary,
    incomplete && "GitHub's file listing reached its limit. Check the full diff manually.",
    ...paths.map((path) => `- ${JSON.stringify(path)}`),
  ].filter(Boolean).join("\n");
  console.log(report);
  if (process.env.GITHUB_STEP_SUMMARY) {
    appendFileSync(process.env.GITHUB_STEP_SUMMARY, `${report}\n`);
  }
}
