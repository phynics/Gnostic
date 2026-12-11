#!/usr/bin/env node

// Synchronizes `Gnostic Roadmap` (user project #6, owner `phynics`) Status
// column values with GitHub `issues` and `pull_request` events.
//
// Usage:
//   node Scripts/roadmap-sync.mjs
//   node Scripts/roadmap-sync.mjs --self-test
//   node Scripts/roadmap-sync.mjs --event-name <name> --event-path <path>

import assert from "node:assert/strict";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { pathToFileURL } from "node:url";

export const ROADMAP_OWNER = "phynics";
export const ROADMAP_PROJECT_NUMBER = 6;
export const ROADMAP_PROJECT_ID = "PVT_kwHOAJdWt84BfLeF";
export const ROADMAP_STATUS_FIELD_ID = "PVTSSF_lAHOAJdWt84BfLeFzhZgLQc";
export const ROADMAP_STATUS_OPTIONS = Object.freeze({
  Backlog: "879264ea",
  Ready: "c946cafb",
  "In progress": "81f8583e",
  "In review": "e7deb2f3",
  Done: "2f88d952",
});

const DEFAULT_REPOSITORY = "phynics/Gnostic";
const CLOSING_KEYWORD_RE = /\b(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?)\b\s*:?/gi;
const BRANCH_ISSUE_RE = /^(?:codex|feature|fix|t3)\/(\d+)(?:-|$)/i;

function escapeRegExp(value) {
  return value.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

export function parseArguments(argv) {
  const options = {
    selfTest: false,
    eventName: null,
    eventPath: null,
  };
  for (let index = 0; index < argv.length; index += 1) {
    const arg = argv[index];
    if (arg === "--self-test") {
      options.selfTest = true;
    } else if (arg === "--event-name") {
      const value = argv[++index];
      if (!value) throw new Error("--event-name requires a value");
      options.eventName = value;
    } else if (arg === "--event-path") {
      const value = argv[++index];
      if (!value) throw new Error("--event-path requires a value");
      options.eventPath = resolve(value);
    } else {
      throw new Error(`Unknown argument: ${arg}`);
    }
  }
  return options;
}

/**
 * Extracts linked/closing issue numbers from PR title, PR body, and branch name.
 * Recognizes GitHub closing keywords (`Closes #N`, `Fixes #N`, `Resolves #N`,
 * including `owner/repo#N` and full GitHub issue URLs for the target repo) and
 * branch prefixes such as `codex/<N>-...`.
 */
export function extractLinkedIssueNumbers({
  title = "",
  body = "",
  branch = "",
  repository = DEFAULT_REPOSITORY,
} = {}) {
  const numbers = [];
  const seen = new Set();
  const addNumber = (raw) => {
    const num = Number.parseInt(raw, 10);
    if (Number.isInteger(num) && num > 0 && !seen.has(num)) {
      seen.add(num);
      numbers.push(num);
    }
  };

  const repoPattern = escapeRegExp(repository);
  const singleRefRe = new RegExp(
    `(?:https:\\/\\/github\\.com\\/${repoPattern}\\/issues\\/|(?:${repoPattern})?#)(\\d+)\\b`,
    "gi"
  );
  // Stop a reference list at a non-reference word other than `and`, so clauses
  // such as `Closes #10 and fixes #20` are handled accurately by the outer loop.
  const refListRe = new RegExp(
    `^\\s*((?:(?:https:\\/\\/github\\.com\\/${repoPattern}\\/issues\\/|(?:${repoPattern})?#)\\d+\\b)(?:\\s*(?:,|&|\\band\\b)\\s*(?:https:\\/\\/github\\.com\\/${repoPattern}\\/issues\\/|(?:${repoPattern})?#)\\d+\\b)*)`,
    "i"
  );

  for (const text of [title ?? "", body ?? ""]) {
    if (!text) continue;
    for (const match of text.matchAll(CLOSING_KEYWORD_RE)) {
      const afterKeyword = text.slice(match.index + match[0].length);
      const lineEnd = afterKeyword.search(/[\r\n]/);
      const restOfLine = lineEnd === -1 ? afterKeyword : afterKeyword.slice(0, lineEnd);
      const listMatch = refListRe.exec(restOfLine);
      if (!listMatch) continue;
      for (const refMatch of listMatch[1].matchAll(singleRefRe)) {
        addNumber(refMatch[1]);
      }
    }
  }

  if (branch) {
    const branchMatch = BRANCH_ISSUE_RE.exec(branch.trim());
    if (branchMatch) {
      addNumber(branchMatch[1]);
    }
  }

  return numbers;
}

/**
 * Computes the next Roadmap status name for an issue given the normalized
 * trigger, its current Status option ID on Project 6 (or `null` if unset),
 * and its GitHub issue state (`open` | `closed`).
 */
export function decideNextStatus({ trigger, currentOptionId = null, issueState = "open" }) {
  switch (trigger) {
    case "issue_opened":
      if (currentOptionId !== null && currentOptionId !== undefined) {
        return { nextStatusName: null, reason: "already has a status" };
      }
      return { nextStatusName: "Backlog", reason: "newly opened issue without status" };

    case "issue_closed":
      if (currentOptionId === ROADMAP_STATUS_OPTIONS.Done) {
        return { nextStatusName: null, reason: "already Done" };
      }
      return { nextStatusName: "Done", reason: "issue closed" };

    case "issue_reopened":
      if (currentOptionId === ROADMAP_STATUS_OPTIONS.Backlog) {
        return { nextStatusName: null, reason: "already Backlog" };
      }
      return { nextStatusName: "Backlog", reason: "issue reopened" };

    case "pr_ready":
      if (issueState !== "open") {
        return { nextStatusName: null, reason: `issue state is '${issueState}', not open` };
      }
      if (currentOptionId === ROADMAP_STATUS_OPTIONS.Done) {
        return { nextStatusName: null, reason: "never move backwards from Done" };
      }
      if (currentOptionId === ROADMAP_STATUS_OPTIONS["In review"]) {
        return { nextStatusName: null, reason: "already In review" };
      }
      return { nextStatusName: "In review", reason: "linked PR is ready for review" };

    default:
      throw new Error(`Unsupported trigger: ${trigger}`);
  }
}

export function createGitHubClient({ projectToken, repoReadToken = projectToken, fetchImpl = fetch } = {}) {
  const graphql = async (query, variables) => {
    const response = await fetchImpl("https://api.github.com/graphql", {
      method: "POST",
      headers: {
        Accept: "application/vnd.github+json",
        Authorization: `Bearer ${projectToken}`,
        "Content-Type": "application/json",
        "User-Agent": "gnostic-roadmap-sync",
      },
      body: JSON.stringify({ query, variables }),
    });
    const payload = await response.json().catch(() => null);
    if (!response.ok) {
      const detail = payload?.message ?? `HTTP ${response.status}`;
      throw new Error(`GitHub GraphQL request failed: ${detail}`);
    }
    if (Array.isArray(payload?.errors) && payload.errors.length > 0) {
      const messages = payload.errors.map((err) => err.message || JSON.stringify(err)).join("; ");
      throw new Error(`GitHub GraphQL error: ${messages}`);
    }
    return payload.data;
  };

  return {
    async getIssue({ repository, issueNumber }) {
      const response = await fetchImpl(
        `https://api.github.com/repos/${repository}/issues/${issueNumber}`,
        {
          headers: {
            Accept: "application/vnd.github+json",
            Authorization: `Bearer ${repoReadToken}`,
            "X-GitHub-Api-Version": "2022-11-28",
            "User-Agent": "gnostic-roadmap-sync",
          },
        }
      );
      if (response.status === 404 || response.status === 410) {
        return null;
      }
      if (!response.ok) {
        throw new Error(
          `Failed to fetch ${repository}#${issueNumber}: HTTP ${response.status}`
        );
      }
      const data = await response.json();
      return {
        number: data.number,
        nodeId: data.node_id,
        state: data.state,
        isPullRequest: Boolean(data.pull_request),
      };
    },

    async ensureProjectItem({ contentId }) {
      const data = await graphql(
        `
          mutation AddRoadmapItem($projectId: ID!, $contentId: ID!) {
            addProjectV2ItemById(input: { projectId: $projectId, contentId: $contentId }) {
              item {
                id
                fieldValueByName(name: "Status") {
                  ... on ProjectV2ItemFieldSingleSelectValue {
                    optionId
                    name
                  }
                }
              }
            }
          }
        `,
        {
          projectId: ROADMAP_PROJECT_ID,
          contentId,
        }
      );
      const item = data?.addProjectV2ItemById?.item;
      if (!item?.id) {
        throw new Error(`addProjectV2ItemById returned no item for content ${contentId}`);
      }
      return {
        itemId: item.id,
        currentOptionId: item.fieldValueByName?.optionId ?? null,
        currentStatusName: item.fieldValueByName?.name ?? null,
      };
    },

    async setItemStatus({ itemId, optionId }) {
      await graphql(
        `
          mutation SetRoadmapStatus($projectId: ID!, $itemId: ID!, $fieldId: ID!, $optionId: String!) {
            updateProjectV2ItemFieldValue(
              input: {
                projectId: $projectId
                itemId: $itemId
                fieldId: $fieldId
                value: { singleSelectOptionId: $optionId }
              }
            ) {
              projectV2Item {
                id
              }
            }
          }
        `,
        {
          projectId: ROADMAP_PROJECT_ID,
          itemId,
          fieldId: ROADMAP_STATUS_FIELD_ID,
          optionId,
        }
      );
    },
  };
}

async function applyTransition({ client, issueNumber, contentId, issueState, trigger, log }) {
  const item = await client.ensureProjectItem({ contentId });
  const decision = decideNextStatus({
    trigger,
    currentOptionId: item.currentOptionId,
    issueState,
  });

  if (!decision.nextStatusName) {
    log(
      `[roadmap-sync] #${issueNumber}: no-op (${decision.reason}; current=${item.currentStatusName ?? "none"})`
    );
    return { issueNumber, changed: false, status: item.currentStatusName ?? null, reason: decision.reason };
  }

  const optionId = ROADMAP_STATUS_OPTIONS[decision.nextStatusName];
  if (!optionId) {
    throw new Error(`Unknown Roadmap status '${decision.nextStatusName}'`);
  }

  await client.setItemStatus({ itemId: item.itemId, optionId });
  log(
    `[roadmap-sync] #${issueNumber}: ${item.currentStatusName ?? "none"} -> ${decision.nextStatusName} (${decision.reason})`
  );
  return {
    issueNumber,
    changed: true,
    status: decision.nextStatusName,
    reason: decision.reason,
  };
}

/**
 * Processes a GitHub Actions event payload and synchronizes matching items on
 * `Gnostic Roadmap` (project #6).
 */
export async function syncRoadmapEvent({
  eventName,
  payload,
  repository = DEFAULT_REPOSITORY,
  projectToken,
  repoReadToken,
  clientFactory = createGitHubClient,
  log = console.log,
} = {}) {
  const token = typeof projectToken === "string" ? projectToken.trim() : "";
  if (!token) {
    log("[roadmap-sync] ROADMAP_PROJECT_TOKEN is not configured; skipping Roadmap status sync.");
    return { skipped: true, reason: "missing-token", results: [] };
  }

  const resolvedRepository = payload?.repository?.full_name || repository || DEFAULT_REPOSITORY;
  const client = clientFactory({
    projectToken: token,
    repoReadToken: (typeof repoReadToken === "string" && repoReadToken.trim()) || token,
  });

  if (eventName === "issues") {
    const action = payload?.action;
    const issue = payload?.issue;
    if (!issue?.node_id || !issue?.number) {
      throw new Error("Missing issue.number or issue.node_id in issues event payload");
    }
    const triggerByAction = {
      opened: "issue_opened",
      closed: "issue_closed",
      reopened: "issue_reopened",
    };
    const trigger = triggerByAction[action];
    if (!trigger) {
      log(`[roadmap-sync] Ignoring unsupported issues action '${action ?? "unknown"}'.`);
      return { skipped: true, reason: `unsupported-action:${action}`, results: [] };
    }

    const result = await applyTransition({
      client,
      issueNumber: issue.number,
      contentId: issue.node_id,
      issueState: issue.state ?? "open",
      trigger,
      log,
    });
    return { skipped: false, results: [result] };
  }

  if (eventName === "pull_request") {
    const action = payload?.action;
    const pr = payload?.pull_request;
    if (!pr) {
      throw new Error("Missing pull_request in pull_request event payload");
    }
    if (!["opened", "ready_for_review", "reopened"].includes(action)) {
      log(`[roadmap-sync] Ignoring unsupported pull_request action '${action ?? "unknown"}'.`);
      return { skipped: true, reason: `unsupported-action:${action}`, results: [] };
    }
    if (pr.draft === true) {
      log(`[roadmap-sync] PR #${pr.number} is a draft; skipping until ready_for_review.`);
      return { skipped: true, reason: "draft-pr", results: [] };
    }

    const issueNumbers = extractLinkedIssueNumbers({
      title: pr.title ?? "",
      body: pr.body ?? "",
      branch: pr.head?.ref ?? "",
      repository: resolvedRepository,
    });
    if (issueNumbers.length === 0) {
      log(`[roadmap-sync] PR #${pr.number}: no linked closing issue numbers found.`);
      return { skipped: false, results: [] };
    }

    const results = [];
    for (const issueNumber of issueNumbers) {
      const issue = await client.getIssue({ repository: resolvedRepository, issueNumber });
      if (!issue) {
        log(`[roadmap-sync] #${issueNumber}: not found in ${resolvedRepository}; skipping.`);
        results.push({ issueNumber, changed: false, status: null, reason: "not-found" });
        continue;
      }
      if (issue.isPullRequest) {
        log(`[roadmap-sync] #${issueNumber}: is a pull request, not an issue; skipping.`);
        results.push({ issueNumber, changed: false, status: null, reason: "is-pull-request" });
        continue;
      }
      if (issue.state !== "open") {
        log(`[roadmap-sync] #${issueNumber}: state is '${issue.state}', not open; skipping.`);
        results.push({ issueNumber, changed: false, status: null, reason: "not-open" });
        continue;
      }
      const result = await applyTransition({
        client,
        issueNumber: issue.number,
        contentId: issue.nodeId,
        issueState: issue.state,
        trigger: "pr_ready",
        log,
      });
      results.push(result);
    }
    return { skipped: false, results };
  }

  log(`[roadmap-sync] Ignoring unsupported event '${eventName ?? "unknown"}'.`);
  return { skipped: true, reason: `unsupported-event:${eventName}`, results: [] };
}

function createFakeBoard({ initialItems = {}, issues = {} } = {}) {
  // initialItems: { [contentId]: { itemId, optionId, statusName } }
  // issues: { [number]: { number, nodeId, state, isPullRequest } }
  const items = new Map(Object.entries(initialItems));
  const mutations = [];
  let nextId = 1;

  const optionNameById = Object.fromEntries(
    Object.entries(ROADMAP_STATUS_OPTIONS).map(([name, id]) => [id, name])
  );

  const client = {
    async getIssue({ issueNumber }) {
      return issues[issueNumber] ?? null;
    },
    async ensureProjectItem({ contentId }) {
      let entry = items.get(contentId);
      if (!entry) {
        entry = { itemId: `PVTI_test_${nextId++}`, optionId: null, statusName: null };
        items.set(contentId, entry);
      }
      return {
        itemId: entry.itemId,
        currentOptionId: entry.optionId,
        currentStatusName: entry.statusName,
      };
    },
    async setItemStatus({ itemId, optionId }) {
      mutations.push({ itemId, optionId });
      for (const entry of items.values()) {
        if (entry.itemId === itemId) {
          entry.optionId = optionId;
          entry.statusName = optionNameById[optionId] ?? null;
          return;
        }
      }
      throw new Error(`Unknown itemId ${itemId}`);
    },
  };

  return { client, items, mutations };
}

export async function selfTest() {
  // 1. CLI argument parsing
  assert.deepEqual(parseArguments([]), { selfTest: false, eventName: null, eventPath: null });
  assert.deepEqual(parseArguments(["--self-test"]), {
    selfTest: true,
    eventName: null,
    eventPath: null,
  });
  assert.throws(() => parseArguments(["--unknown"]), /Unknown argument/);

  // 2. Linked issue parsing
  assert.deepEqual(
    extractLinkedIssueNumbers({
      title: "ci(roadmap): automate sync",
      body: "Closes #555\nParent: #551\nRelated: #548\nFixes phynics/Gnostic#12, #34 and https://github.com/phynics/Gnostic/issues/56\nResolves other/repo#999",
      branch: "codex/555-roadmap-status-sync",
    }),
    [555, 12, 34, 56]
  );
  assert.deepEqual(
    extractLinkedIssueNumbers({
      title: "Fix (#555)",
      body: "Closes #10. Fixes https://github.com/phynics/Gnostic/issues/20 and #30",
      branch: "codex/timeline-bound-backend-sessions",
    }),
    [10, 20, 30]
  );
  assert.deepEqual(
    extractLinkedIssueNumbers({
      title: "feat: branch only",
      body: "",
      branch: "codex/777-something",
    }),
    [777]
  );

  // 3. Pure state transitions
  assert.equal(decideNextStatus({ trigger: "issue_opened", currentOptionId: null }).nextStatusName, "Backlog");
  assert.equal(
    decideNextStatus({ trigger: "issue_opened", currentOptionId: ROADMAP_STATUS_OPTIONS.Ready }).nextStatusName,
    null
  );
  assert.equal(
    decideNextStatus({ trigger: "issue_closed", currentOptionId: ROADMAP_STATUS_OPTIONS["In progress"] })
      .nextStatusName,
    "Done"
  );
  assert.equal(
    decideNextStatus({ trigger: "issue_closed", currentOptionId: ROADMAP_STATUS_OPTIONS.Done }).nextStatusName,
    null
  );
  assert.equal(
    decideNextStatus({ trigger: "issue_reopened", currentOptionId: ROADMAP_STATUS_OPTIONS.Done }).nextStatusName,
    "Backlog"
  );
  assert.equal(
    decideNextStatus({ trigger: "issue_reopened", currentOptionId: ROADMAP_STATUS_OPTIONS.Backlog })
      .nextStatusName,
    null
  );
  assert.equal(
    decideNextStatus({
      trigger: "pr_ready",
      currentOptionId: ROADMAP_STATUS_OPTIONS["In progress"],
      issueState: "open",
    }).nextStatusName,
    "In review"
  );
  assert.equal(
    decideNextStatus({
      trigger: "pr_ready",
      currentOptionId: ROADMAP_STATUS_OPTIONS.Done,
      issueState: "open",
    }).nextStatusName,
    null
  );
  assert.equal(
    decideNextStatus({
      trigger: "pr_ready",
      currentOptionId: ROADMAP_STATUS_OPTIONS.Backlog,
      issueState: "closed",
    }).nextStatusName,
    null
  );

  // 4. Secret-absent behavior (clean no-op, exit 0)
  const logs = [];
  const secretMissing = await syncRoadmapEvent({
    eventName: "issues",
    payload: { action: "opened", issue: { number: 1, node_id: "I_1", state: "open" } },
    projectToken: "",
    log: (msg) => logs.push(msg),
  });
  assert.equal(secretMissing.skipped, true);
  assert.equal(secretMissing.reason, "missing-token");
  assert.ok(logs.some((line) => line.includes("ROADMAP_PROJECT_TOKEN")));

  // 5. End-to-end issue & PR lifecycle transitions with idempotency
  const board = createFakeBoard({
    initialItems: {
      I_ready: {
        itemId: "PVTI_ready",
        optionId: ROADMAP_STATUS_OPTIONS.Ready,
        statusName: "Ready",
      },
      I_done_open: {
        itemId: "PVTI_done_open",
        optionId: ROADMAP_STATUS_OPTIONS.Done,
        statusName: "Done",
      },
    },
    issues: {
      100: { number: 100, nodeId: "I_100", state: "open", isPullRequest: false },
      101: { number: 101, nodeId: "I_done_open", state: "open", isPullRequest: false },
      102: { number: 102, nodeId: "I_closed", state: "closed", isPullRequest: false },
      103: { number: 103, nodeId: "PR_103", state: "open", isPullRequest: true },
    },
  });
  const factory = () => board.client;

  // Newly opened issue -> Backlog
  const openRes = await syncRoadmapEvent({
    eventName: "issues",
    payload: { action: "opened", issue: { number: 100, node_id: "I_100", state: "open" } },
    projectToken: "fake-token",
    clientFactory: factory,
    log: () => {},
  });
  assert.equal(openRes.results[0].status, "Backlog");
  assert.equal(board.items.get("I_100").optionId, ROADMAP_STATUS_OPTIONS.Backlog);

  // Newly opened issue already on board with Ready -> preserved (no-op)
  const openReadyRes = await syncRoadmapEvent({
    eventName: "issues",
    payload: { action: "opened", issue: { number: 200, node_id: "I_ready", state: "open" } },
    projectToken: "fake-token",
    clientFactory: factory,
    log: () => {},
  });
  assert.equal(openReadyRes.results[0].changed, false);
  assert.equal(board.items.get("I_ready").optionId, ROADMAP_STATUS_OPTIONS.Ready);

  // Draft PR -> skipped
  const draftPrRes = await syncRoadmapEvent({
    eventName: "pull_request",
    payload: {
      action: "opened",
      pull_request: {
        number: 500,
        draft: true,
        title: "WIP",
        body: "Closes #100",
        head: { ref: "codex/100-work" },
      },
    },
    projectToken: "fake-token",
    clientFactory: factory,
    log: () => {},
  });
  assert.equal(draftPrRes.skipped, true);
  assert.equal(draftPrRes.reason, "draft-pr");
  assert.equal(board.items.get("I_100").optionId, ROADMAP_STATUS_OPTIONS.Backlog);

  // Ready PR -> #100 moves to In review, #101 stays Done, #102 (closed) skipped, #103 (PR) skipped
  const prRes = await syncRoadmapEvent({
    eventName: "pull_request",
    payload: {
      action: "ready_for_review",
      pull_request: {
        number: 500,
        draft: false,
        title: "feat: implement #100",
        body: "Closes #100\nFixes #101\nResolves #102\nCloses #103\nCloses #999",
        head: { ref: "codex/100-work" },
      },
    },
    projectToken: "fake-token",
    clientFactory: factory,
    log: () => {},
  });
  assert.equal(board.items.get("I_100").optionId, ROADMAP_STATUS_OPTIONS["In review"]);
  assert.equal(board.items.get("I_done_open").optionId, ROADMAP_STATUS_OPTIONS.Done);
  assert.equal(prRes.results.find((r) => r.issueNumber === 101).reason, "never move backwards from Done");
  assert.equal(prRes.results.find((r) => r.issueNumber === 102).reason, "not-open");
  assert.equal(prRes.results.find((r) => r.issueNumber === 103).reason, "is-pull-request");
  assert.equal(prRes.results.find((r) => r.issueNumber === 999).reason, "not-found");

  // Idempotent repeat of PR ready_for_review -> no extra mutation
  const mutationsBefore = board.mutations.length;
  const prRepeat = await syncRoadmapEvent({
    eventName: "pull_request",
    payload: {
      action: "ready_for_review",
      pull_request: {
        number: 500,
        draft: false,
        title: "feat: implement #100",
        body: "Closes #100",
        head: { ref: "codex/100-work" },
      },
    },
    projectToken: "fake-token",
    clientFactory: factory,
    log: () => {},
  });
  assert.equal(prRepeat.results[0].changed, false);
  assert.equal(board.mutations.length, mutationsBefore);

  // Closed issue -> Done
  await syncRoadmapEvent({
    eventName: "issues",
    payload: { action: "closed", issue: { number: 100, node_id: "I_100", state: "closed" } },
    projectToken: "fake-token",
    clientFactory: factory,
    log: () => {},
  });
  assert.equal(board.items.get("I_100").optionId, ROADMAP_STATUS_OPTIONS.Done);

  // Reopened issue -> Backlog (moves out of Done only on explicit reopen)
  await syncRoadmapEvent({
    eventName: "issues",
    payload: { action: "reopened", issue: { number: 100, node_id: "I_100", state: "open" } },
    projectToken: "fake-token",
    clientFactory: factory,
    log: () => {},
  });
  assert.equal(board.items.get("I_100").optionId, ROADMAP_STATUS_OPTIONS.Backlog);

  // 6. Verify reading from event-path file works
  const scratchDir = mkdtempSync(join(tmpdir(), "roadmap-sync-test-"));
  try {
    const eventFile = join(scratchDir, "event.json");
    writeFileSync(
      eventFile,
      JSON.stringify({ action: "opened", issue: { number: 1, node_id: "I_1", state: "open" } })
    );
    const parsed = JSON.parse(readFileSync(eventFile, "utf8"));
    const res = await syncRoadmapEvent({
      eventName: "issues",
      payload: parsed,
      projectToken: "",
      log: () => {},
    });
    assert.equal(res.skipped, true);
  } finally {
    rmSync(scratchDir, { recursive: true, force: true });
  }

  console.log("Roadmap sync self-tests passed");
}

async function main() {
  const options = parseArguments(process.argv.slice(2));
  if (options.selfTest) {
    await selfTest();
    return;
  }

  const eventName = options.eventName ?? process.env.GITHUB_EVENT_NAME;
  const eventPath = options.eventPath ?? process.env.GITHUB_EVENT_PATH;
  const projectToken = process.env.ROADMAP_PROJECT_TOKEN ?? "";

  if (!projectToken.trim()) {
    console.log("[roadmap-sync] ROADMAP_PROJECT_TOKEN is not configured; skipping Roadmap status sync.");
    return;
  }
  if (!eventName || !eventPath) {
    throw new Error("GITHUB_EVENT_NAME and GITHUB_EVENT_PATH (or --event-name / --event-path) are required");
  }

  const payload = JSON.parse(readFileSync(eventPath, "utf8"));
  await syncRoadmapEvent({
    eventName,
    payload,
    repository: process.env.GITHUB_REPOSITORY || DEFAULT_REPOSITORY,
    projectToken,
    repoReadToken: process.env.GITHUB_TOKEN || projectToken,
  });
}

if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
  await main();
}
