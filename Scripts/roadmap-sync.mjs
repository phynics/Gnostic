#!/usr/bin/env node

// Synchronizes `Gnostic Roadmap` (user project #6, owner `phynics`) Status
// column values with GitHub `issues` and `workflow_run` events.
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
const REPOSITORY_ID = 1320412103;
const PR_SIGNAL_FILE = "roadmap-pr-signal.yml";
const PR_SIGNAL_PATH = `.github/workflows/${PR_SIGNAL_FILE}`;

function isGitHubNumber(value) {
  return Number.isSafeInteger(value) && value > 0;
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
  return pr?.state === "OPEN" && pr.isDraft === false && defaultBranch && pr.baseRefName === defaultBranch &&
    pr.headRepository?.nameWithOwner?.toLowerCase() === repository.toLowerCase();
}

export function createGitHubClient({ projectToken, repoReadToken = projectToken, fetchImpl = fetch } = {}) {
  const rest = async (repository, endpoint) => {
    const response = await fetchImpl(`https://api.github.com/repos/${repository}/${endpoint}`, {
      redirect: "error",
      headers: {
        Accept: "application/vnd.github+json",
        Authorization: `Bearer ${repoReadToken}`,
        "X-GitHub-Api-Version": "2022-11-28",
        "User-Agent": "gnostic-roadmap-sync",
      },
    });
    if (response.status === 404 || response.status === 410) return null;
    if (!response.ok) throw new Error(`GitHub REST request failed: HTTP ${response.status}`);
    return response.json();
  };

  const graphql = async (query, variables, token = projectToken) => {
    const response = await fetchImpl("https://api.github.com/graphql", {
      method: "POST",
      redirect: "error",
      headers: {
        Accept: "application/vnd.github+json",
        Authorization: `Bearer ${token}`,
        "Content-Type": "application/json",
        "User-Agent": "gnostic-roadmap-sync",
      },
      body: JSON.stringify({ query, variables }),
    });
    const payload = await response.json().catch(() => null);
    if (!response.ok) throw new Error(`GitHub GraphQL request failed: HTTP ${response.status}`);
    if (Array.isArray(payload?.errors) && payload.errors.length > 0) {
      throw new Error("GitHub GraphQL returned errors");
    }
    return payload.data;
  };

  return {
    async getIssue({ repository, issueNumber }) {
      const data = await rest(repository, `issues/${issueNumber}`);
      if (!data) return null;
      return {
        number: data.number,
        nodeId: data.node_id,
        state: data.state,
        isPullRequest: Boolean(data.pull_request),
      };
    },

    async resolvePullRequestRun({ repository, runId }) {
      const run = await rest(repository, `actions/runs/${runId}`);
      if (run?.id !== runId || run.event !== "pull_request" || run.status !== "completed" ||
          run.conclusion !== "success" || run.run_attempt !== 1 || run.path !== PR_SIGNAL_PATH ||
          run.repository?.id !== REPOSITORY_ID || run.head_repository?.id !== REPOSITORY_ID ||
          typeof run.head_branch !== "string" || !run.head_branch ||
          typeof run.head_sha !== "string" || !/^[0-9a-f]{40}$/.test(run.head_sha) ||
          !Array.isArray(run.pull_requests) || run.pull_requests.length > 1) return null;

      const workflow = await rest(repository, `actions/workflows/${PR_SIGNAL_FILE}`);
      if (workflow?.state !== "active" || workflow.path !== PR_SIGNAL_PATH ||
          !isGitHubNumber(workflow.id) || workflow.id !== run.workflow_id) return null;

      // GitHub may omit the association even for same-repository PRs. Resolve a
      // unique candidate from the run's GitHub-recorded head, including closed
      // candidates so branch reuse cannot silently redirect an old signal.
      const params = new URLSearchParams({ state: "all", head: `${ROADMAP_OWNER}:${run.head_branch}`, per_page: "100" });
      const pulls = await rest(repository, `pulls?${params}`);
      if (!Array.isArray(pulls) || pulls.length >= 100) return null;
      const candidates = pulls.filter((pr) =>
        isGitHubNumber(pr.number) && pr.base?.repo?.id === REPOSITORY_ID &&
        pr.head?.repo?.id === REPOSITORY_ID && pr.head.ref === run.head_branch &&
        pr.head.sha === run.head_sha && Date.parse(pr.created_at) <= Date.parse(run.created_at)
      );
      if (candidates.length !== 1) return null;
      const [pull] = candidates;
      if (run.pull_requests.length === 1 && run.pull_requests[0]?.number !== pull.number) return null;
      return { pullRequestNumber: pull.number, headRef: run.head_branch, headSha: run.head_sha };
    },

    async getPullRequestIssueNumbers({ repository, pullRequestNumber, headRef, headSha }) {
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
                  headRefName
                  headRefOid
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
        if (!isEligiblePullRequest(pr, repository, repo?.defaultBranchRef?.name) ||
            pr.headRefName !== headRef || pr.headRefOid !== headSha) return null;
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
    if (!isGitHubNumber(issueNumber)) {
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

  if (eventName === "workflow_run") {
    const runId = payload?.workflow_run?.id;
    if (payload?.action !== "completed" || !isGitHubNumber(runId)) {
      return { skipped: true, reason: "unsupported-workflow-run", results: [] };
    }
    if (typeof repoReadToken !== "string" || !repoReadToken.trim()) {
      log("[roadmap-sync] GITHUB_TOKEN is required to verify the PR signal; skipping.");
      return { skipped: true, reason: "missing-repo-token", results: [] };
    }
    const pullRequest = await client.resolvePullRequestRun({ repository: resolvedRepository, runId });
    if (!pullRequest) {
      log("[roadmap-sync] No unique pull request for an eligible PR signal; skipping.");
      return { skipped: true, reason: "ineligible-pr-signal", results: [] };
    }
    const prNumber = pullRequest.pullRequestNumber;
    const issueNumbers = await client.getPullRequestIssueNumbers({
      repository: resolvedRepository,
      ...pullRequest,
    });
    if (issueNumbers === null) {
      log(`[roadmap-sync] PR #${prNumber} is stale or outside the Roadmap workflow scope; skipping.`);
      return { skipped: true, reason: "ineligible-pr", results: [] };
    }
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
    async resolvePullRequestRun({ runId }) {
      return { pullRequestNumber: runId };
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

async function testWorkflowRun() {
  const repo = { id: 1320412103 };
  const path = ".github/workflows/roadmap-pr-signal.yml";
  const branch = "codex/100-work";
  const sha = "a".repeat(40);
  const run = {
    id: 900, workflow_id: 80, path, event: "pull_request", status: "completed",
    conclusion: "success", run_attempt: 1, repository: repo, head_repository: repo,
    head_branch: branch, head_sha: sha, created_at: "2026-12-20T12:00:01Z", pull_requests: [],
  };
  const pull = {
    number: 500, created_at: "2026-12-20T12:00:00Z",
    head: { repo, ref: branch, sha }, base: { repo },
  };
  const linkedPr = {
    state: "OPEN", isDraft: false, baseRefName: "main", headRefName: branch, headRefOid: sha,
    headRepository: { nameWithOwner: DEFAULT_REPOSITORY },
    closingIssuesReferences: {
      nodes: [
        { number: 100, repository: { nameWithOwner: DEFAULT_REPOSITORY } },
        { number: 101, repository: { nameWithOwner: "other/repository" } },
      ],
      pageInfo: { hasNextPage: false },
    },
  };

  async function dispatch({
    liveRun = run, pulls = [pull], pr = linkedPr, workflow = { id: 80, path, state: "active" },
    action = "completed", eventName = "workflow_run", repoReadToken = "repo-token",
  } = {}) {
    const runId = liveRun?.id ?? run.id;
    const writes = [];
    const fetchImpl = async (url, options) => {
      const endpoint = new URL(url);
      assert.equal(endpoint.origin, "https://api.github.com");
      const repoPath = `/repos/${DEFAULT_REPOSITORY}`;
      const data = (body) => Response.json(body);
      const token = options.headers.Authorization;
      switch (endpoint.pathname) {
        case `${repoPath}/actions/runs/${runId}`:
          assert.equal(token, "Bearer repo-token");
          return data(liveRun);
        case `${repoPath}/actions/workflows/roadmap-pr-signal.yml`:
          assert.equal(token, "Bearer repo-token");
          return data(workflow);
        case `${repoPath}/pulls`:
          assert.equal(token, "Bearer repo-token");
          assert.equal(endpoint.searchParams.get("head"), `phynics:${branch}`);
          assert.equal(endpoint.searchParams.get("state"), "all");
          return data(pulls);
        case `${repoPath}/issues/100`:
          assert.equal(token, "Bearer repo-token");
          return data({ number: 100, node_id: "I_100", state: "open" });
        case "/graphql": {
          const { query, variables } = JSON.parse(options.body);
          if (query.includes("LinkedRoadmapIssues")) {
            assert.equal(token, "Bearer repo-token");
            assert.equal(variables.number, 500);
            return data({ data: { repository: { defaultBranchRef: { name: "main" }, pullRequest: pr } } });
          }
          assert.equal(token, "Bearer project-token");
          if (query.includes("AddRoadmapItem")) {
            writes.push(variables.contentId);
            return data({ data: { addProjectV2ItemById: { item: { id: "PVTI_100" } } } });
          }
          assert.ok(query.includes("SetRoadmapStatus"));
          writes.push(variables.optionId);
          return data({ data: {} });
        }
        default:
          assert.fail(`Unexpected endpoint ${endpoint.pathname}`);
      }
    };
    const result = await syncRoadmapEvent({
      eventName,
      // The handler may use the run ID as a lookup key. All other PR/run data must come from GitHub.
      payload: { action, workflow_run: { id: runId, event: "push", head_sha: "untrusted", pull_requests: [{ number: 999 }] } },
      projectToken: "project-token",
      repoReadToken,
      clientFactory: (options) => createGitHubClient({ ...options, fetchImpl }),
      log: () => {},
    });
    return { result, writes };
  }

  const eligible = await dispatch();
  assert.equal(eligible.result.results[0]?.status, "In review");
  assert.deepEqual(eligible.writes, ["I_100", ROADMAP_STATUS_OPTIONS["In review"]]);
  assert.deepEqual((await dispatch({ liveRun: { ...run, pull_requests: [{ number: 500 }] } })).writes, eligible.writes);
  const noLinks = await dispatch({ pr: {
    ...linkedPr,
    closingIssuesReferences: { nodes: [], pageInfo: { hasNextPage: false } },
  } });
  assert.deepEqual(noLinks.writes, []);
  assert.deepEqual(noLinks.result.results, []);

  // A push can invalidate a queued opening signal. The synchronize run for
  // the new head must still move the linked issue into review.
  const newHead = "b".repeat(40);
  const updatedPull = { ...pull, head: { ...pull.head, sha: newHead } };
  const updatedLink = { ...linkedPr, headRefOid: newHead };
  const staleOpening = await dispatch({ pulls: [updatedPull], pr: updatedLink });
  assert.equal(staleOpening.result.reason, "ineligible-pr-signal");
  assert.deepEqual(staleOpening.writes, []);
  const synchronized = await dispatch({
    liveRun: { ...run, id: 901, head_sha: newHead, created_at: "2026-12-20T12:00:02Z" },
    pulls: [updatedPull],
    pr: updatedLink,
  });
  assert.equal(synchronized.result.results[0]?.status, "In review");
  assert.deepEqual(synchronized.writes, eligible.writes);

  for (const rejected of [
    { action: "requested" },
    { eventName: "pull_request" },
    { eventName: "pull_request_target" },
    { repoReadToken: "" },
    { liveRun: null },
    { liveRun: { ...run, event: "workflow_dispatch" } },
    { liveRun: { ...run, conclusion: "action_required" } },
    { liveRun: { ...run, status: "queued" } },
    { liveRun: { ...run, run_attempt: 2 } },
    { liveRun: { ...run, workflow_id: 81 } },
    { liveRun: { ...run, path: ".github/workflows/other.yml" } },
    { liveRun: { ...run, head_repository: { id: 1 } } },
    { liveRun: { ...run, pull_requests: [{ number: 999 }] } },
    { liveRun: { ...run, pull_requests: [{ number: 500 }, { number: 501 }] } },
    { workflow: { id: 80, path, state: "disabled_manually" } },
    { pulls: [] },
    { pulls: [pull, { ...pull, number: 501 }] },
    { pulls: [{ ...pull, head: { ...pull.head, repo: { id: 1 } } }] },
    { pulls: [{ ...pull, created_at: "2026-12-20T12:00:02Z" }] },
    { pulls: [{ ...pull, head: { ...pull.head, sha: "b".repeat(40) } }] },
    { pr: { ...linkedPr, state: "CLOSED" } },
    { pr: { ...linkedPr, isDraft: true } },
    { pr: { ...linkedPr, baseRefName: "other" } },
    { pr: { ...linkedPr, headRefOid: "b".repeat(40) } },
  ]) {
    const { result, writes } = await dispatch(rejected);
    assert.deepEqual(writes, [], JSON.stringify(rejected));
    assert.equal(result.skipped, true, JSON.stringify(rejected));
  }
}

function testWorkflowConfiguration() {
  const signal = readFileSync(new URL(`../${PR_SIGNAL_PATH}`, import.meta.url), "utf8");
  const sync = readFileSync(new URL("../.github/workflows/roadmap-sync.yml", import.meta.url), "utf8");
  const triggerBlock = (yaml) => yaml.match(/^on:\n(?: +[^\n]+\n)*/m)?.[0].trimEnd();
  assert.equal(triggerBlock(signal), [
    "on:",
    "  pull_request:",
    "    branches: [main]",
    "    types: [opened, ready_for_review, reopened, edited, synchronize]",
  ].join("\n"));
  assert.equal(triggerBlock(sync), [
    "on:",
    "  issues:",
    "    types: [opened, closed, reopened]",
    "  workflow_run:",
    `    workflows: [${signal.match(/^name: (.+)$/m)?.[1]}]`,
    "    types: [completed]",
  ].join("\n"));
  assert.match(signal, /^permissions: \{\}$/m);
  assert.doesNotMatch(signal, /\b(?:uses|secrets):|\$\{\{/);
  assert.match(sync, /^concurrency:\n  group: gnostic-roadmap-sync\n  queue: max$/m);
  const actions = [...sync.matchAll(/\buses: (.+)/g)].map((match) => match[1]);
  assert.equal(actions.length, 1);
  assert.match(actions[0], /^actions\/checkout@\S+$/);
  assert.match(sync, /ref: \$\{\{ github\.sha \}\}\n +persist-credentials: false/);
}

export async function selfTest() {
  testWorkflowConfiguration();
  await testWorkflowRun();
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

  // Ready PR -> #100 moves to In review, #101 stays Done, #102 (closed) skipped, #103 (PR) skipped
  const prEvent = {
    eventName: "workflow_run",
    payload: { action: "completed", workflow_run: { id: 500 } },
    projectToken: "fake-token",
    repoReadToken: "fake-repo-token",
    clientFactory: factory,
    log: () => {},
  };
  const prRes = await syncRoadmapEvent(prEvent);
  assert.equal(board.items.get("I_100").optionId, ROADMAP_STATUS_OPTIONS["In review"]);
  assert.equal(board.items.get("I_done_open").optionId, ROADMAP_STATUS_OPTIONS.Done);
  assert.equal(prRes.results.find((r) => r.issueNumber === 101).reason, "never move backwards from Done");
  assert.equal(prRes.results.find((r) => r.issueNumber === 102).reason, "not-open");
  assert.equal(prRes.results.find((r) => r.issueNumber === 103).reason, "is-pull-request");
  assert.equal(prRes.results.find((r) => r.issueNumber === 999).reason, "not-found");

  // Idempotent repeat of PR ready_for_review -> no extra mutation
  const mutationsBefore = board.mutations.length;
  const prRepeat = await syncRoadmapEvent(prEvent);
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
  const earlyPr = await syncRoadmapEvent(prEvent);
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
    repoReadToken: process.env.GITHUB_TOKEN,
  });
}

if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
  await main();
}
