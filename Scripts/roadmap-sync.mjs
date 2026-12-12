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
      if (currentOptionId !== null && currentOptionId !== ROADMAP_STATUS_OPTIONS.Done) {
        return { nextStatusName: null, reason: "already has an open-issue status" };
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

function isEligiblePullRequest(pr, repository, defaultBranch) {
  return pr?.state === "OPEN" && !pr.isDraft && pr.baseRefName === defaultBranch &&
    pr.headRepository?.nameWithOwner?.toLowerCase() === repository.toLowerCase();
}

export function createGitHubClient({ projectToken, repoReadToken = projectToken, fetchImpl = fetch } = {}) {
  const graphql = async (query, variables, token = projectToken) => {
    const response = await fetchImpl("https://api.github.com/graphql", {
      method: "POST",
      headers: {
        Accept: "application/vnd.github+json",
        Authorization: `Bearer ${token}`,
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

    async getPullRequestIssueNumbers({ repository, pullRequestNumber }) {
      const [owner, name] = repository.split("/");
      let cursor = null;
      const issues = [];
      do {
        const data = await graphql(
          `
            query LinkedRoadmapIssues($owner: String!, $name: String!, $number: Int!, $cursor: String) {
              repository(owner: $owner, name: $name) {
                defaultBranchRef { name }
                pullRequest(number: $number) {
                  state
                  isDraft
                  baseRefName
                  headRepository { nameWithOwner }
                  closingIssuesReferences(first: 100, after: $cursor) {
                    nodes { number repository { nameWithOwner } }
                    pageInfo { hasNextPage endCursor }
                  }
                }
              }
            }
          `,
          { owner, name, number: pullRequestNumber, cursor },
          repoReadToken
        );
        const repo = data?.repository;
        const pr = repo?.pullRequest;
        if (!isEligiblePullRequest(pr, repository, repo?.defaultBranchRef?.name)) return null;
        const links = pr.closingIssuesReferences;
        for (const issue of links.nodes) {
          if (issue?.repository?.nameWithOwner?.toLowerCase() === repository.toLowerCase()) issues.push(issue.number);
        }
        cursor = links.pageInfo.hasNextPage ? links.pageInfo.endCursor : null;
      } while (cursor);
      return [...new Set(issues)];
    },

    async hasEligiblePullRequest({ repository, issueNumber }) {
      const [owner, name] = repository.split("/");
      let cursor = null;
      do {
        const data = await graphql(
          `
            query RoadmapIssuePullRequests($owner: String!, $name: String!, $number: Int!, $cursor: String) {
              repository(owner: $owner, name: $name) {
                defaultBranchRef { name }
                issue(number: $number) {
                  closedByPullRequestsReferences(first: 100, after: $cursor) {
                    nodes { state isDraft baseRefName headRepository { nameWithOwner } }
                    pageInfo { hasNextPage endCursor }
                  }
                }
              }
            }
          `,
          { owner, name, number: issueNumber, cursor },
          repoReadToken
        );
        const repo = data?.repository;
        const links = repo?.issue?.closedByPullRequestsReferences;
        if (!links) return false;
        if (links.nodes.some((pr) => isEligiblePullRequest(pr, repository, repo.defaultBranchRef?.name))) return true;
        cursor = links.pageInfo.hasNextPage ? links.pageInfo.endCursor : null;
      } while (cursor);
      return false;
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

async function applyTransition({ client, repository, issueNumber, contentId, issueState, trigger, log }) {
  const item = await client.ensureProjectItem({ contentId });
  let decision = decideNextStatus({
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

  if (trigger === "issue_reopened" &&
      await client.hasEligiblePullRequest({ repository, issueNumber })) {
    // A PR run may already have declined to move the still-Done card.
    decision = { nextStatusName: "In review", reason: "issue reopened with a linked PR ready for review" };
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

  const resolvedRepository = repository || DEFAULT_REPOSITORY;
  if (resolvedRepository.toLowerCase() !== DEFAULT_REPOSITORY.toLowerCase() ||
      (payload?.repository?.full_name && payload.repository.full_name.toLowerCase() !== resolvedRepository.toLowerCase())) {
    return { skipped: true, reason: "other-repository", results: [] };
  }
  const client = clientFactory({
    projectToken: token,
    repoReadToken: (typeof repoReadToken === "string" && repoReadToken.trim()) || token,
  });

  if (eventName === "issues") {
    const action = payload?.action;
    const issueNumber = payload?.issue?.number;
    if (!Number.isSafeInteger(issueNumber) || issueNumber <= 0) {
      throw new Error("Missing or invalid issue.number in issues event payload");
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

    const issue = await client.getIssue({ repository: resolvedRepository, issueNumber });
    const expectedState = action === "closed" ? "closed" : "open";
    if (!issue || issue.isPullRequest || issue.state !== expectedState) {
      return { skipped: true, reason: "stale-issue-event", results: [] };
    }
    const result = await applyTransition({
      client,
      repository: resolvedRepository,
      issueNumber: issue.number,
      contentId: issue.nodeId,
      issueState: issue.state,
      trigger,
      log,
    });
    return { skipped: false, results: [result] };
  }

  if (eventName === "pull_request_target") {
    const action = payload?.action;
    if (!["opened", "ready_for_review", "reopened", "edited"].includes(action)) {
      return { skipped: true, reason: `unsupported-action:${action}`, results: [] };
    }
    const prNumber = payload?.pull_request?.number;
    if (!Number.isSafeInteger(prNumber) || prNumber <= 0) {
      throw new Error("Missing or invalid pull_request.number in event payload");
    }
    const issueNumbers = await client.getPullRequestIssueNumbers({
      repository: resolvedRepository,
      pullRequestNumber: prNumber,
    });
    if (issueNumbers === null) return { skipped: true, reason: "ineligible-pr", results: [] };
    if (issueNumbers.length === 0) {
      log(`[roadmap-sync] PR #${prNumber}: no linked closing issue numbers found.`);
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
        repository: resolvedRepository,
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

function createFakeBoard({ initialItems = {}, issues = {}, pullRequests = {} } = {}) {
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
    async getPullRequestIssueNumbers({ pullRequestNumber }) {
      return pullRequests[pullRequestNumber] ?? null;
    },
    async hasEligiblePullRequest({ issueNumber }) {
      return Object.values(pullRequests).some((links) => links.includes(issueNumber));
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

  return { client, items, mutations, issues, removePullRequest: (number) => delete pullRequests[number] };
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
    pullRequests: { 500: [100, 101, 102, 103, 999] },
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
      200: { number: 200, nodeId: "I_ready", state: "open", isPullRequest: false },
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
    eventName: "pull_request_target",
    payload: {
      action: "opened",
      pull_request: {
        number: 501,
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
  assert.equal(draftPrRes.reason, "ineligible-pr");
  assert.equal(board.items.get("I_100").optionId, ROADMAP_STATUS_OPTIONS.Backlog);

  // Ready PR -> #100 moves to In review, #101 stays Done, #102 (closed) skipped, #103 (PR) skipped
  const prRes = await syncRoadmapEvent({
    eventName: "pull_request_target",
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
    eventName: "pull_request_target",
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
  board.issues[100].state = "closed";
  await syncRoadmapEvent({
    eventName: "issues",
    payload: { action: "closed", issue: { number: 100, node_id: "I_100", state: "closed" } },
    projectToken: "fake-token",
    clientFactory: factory,
    log: () => {},
  });
  assert.equal(board.items.get("I_100").optionId, ROADMAP_STATUS_OPTIONS.Done);

  const reopenEvent = {
    eventName: "issues",
    payload: { action: "reopened", issue: { number: 100, node_id: "I_100", state: "open" } },
    projectToken: "fake-token",
    clientFactory: factory,
    log: () => {},
  };
  const stale = await syncRoadmapEvent(reopenEvent);
  assert.equal(stale.reason, "stale-issue-event");
  assert.equal(board.items.get("I_100").optionId, ROADMAP_STATUS_OPTIONS.Done);

  // Reopened issue -> Backlog (moves out of Done only on explicit reopen)
  board.issues[100].state = "open";
  const earlyPr = await syncRoadmapEvent({
    eventName: "pull_request_target",
    payload: { action: "opened", pull_request: { number: 500 } },
    projectToken: "fake-token",
    clientFactory: factory,
    log: () => {},
  });
  assert.equal(earlyPr.results[0].reason, "never move backwards from Done");
  assert.equal((await syncRoadmapEvent(reopenEvent)).results[0].status, "In review");

  // An issue with no eligible linked PR still resets to Backlog.
  board.issues[100].state = "closed";
  await syncRoadmapEvent({
    ...reopenEvent,
    payload: { action: "closed", issue: { number: 100 } },
  });
  board.issues[100].state = "open";
  // Removing the test PR simulates a close between the two issue events.
  board.removePullRequest(500);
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
