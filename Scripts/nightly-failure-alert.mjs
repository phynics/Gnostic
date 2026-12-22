#!/usr/bin/env node

// Posts one comment on a nightly workflow's tracking issue once its scheduled
// runs fail repeatedly, and reopens the issue if it is closed. A failure in the
// alerting itself is a warning, never a second failure.
//
// Environment: GH_TOKEN, GITHUB_REPOSITORY, GITHUB_RUN_ID, GITHUB_SHA, RUN_URL,
// WORKFLOW_FILE, ISSUE_NUMBER, UPSTREAM_NAME, UPSTREAM_REVISION and
// FAILURE_THRESHOLD (default 2).

import { execFileSync } from "node:child_process";

function ghApi(endpoint, extraArgs = [], body = undefined) {
  const args = ["api", endpoint, ...extraArgs];
  const options = {
    encoding: "utf8",
    stdio: [body === undefined ? "ignore" : "pipe", "pipe", "pipe"],
  };
  if (body !== undefined) {
    args.push("--input", "-");
    options.input = JSON.stringify(body);
  }
  const stdout = execFileSync("gh", args, options);
  return stdout.trim() ? JSON.parse(stdout) : null;
}

function hasAlertComment(comments, marker, runId, runUrl, todayUtc) {
  for (const comment of Array.isArray(comments) ? comments : []) {
    const body = comment?.body || "";
    const createdDay = String(comment?.created_at || "").slice(0, 10);
    const sameRun =
      (runUrl && body.includes(runUrl)) ||
      (body.includes(marker) && body.includes(`run=${runId} `));
    const sameDay =
      body.includes(marker) &&
      (body.includes(`date=${todayUtc} `) || createdDay === todayUtc);
    if (sameRun || sameDay) return true;
  }
  return false;
}

try {
  const repo = process.env.GITHUB_REPOSITORY;
  const runId = String(process.env.GITHUB_RUN_ID || "");
  const sha = process.env.GITHUB_SHA || "unknown";
  const runUrl = process.env.RUN_URL || "";
  const issueNumber = process.env.ISSUE_NUMBER || "";
  const workflowFile = process.env.WORKFLOW_FILE || "";
  const upstreamName = process.env.UPSTREAM_NAME || "Upstream";
  const threshold = Number.parseInt(process.env.FAILURE_THRESHOLD || "2", 10);
  const upstreamRevision = process.env.UPSTREAM_REVISION || "unknown";
  const todayUtc = new Date().toISOString().slice(0, 10);

  if (!repo || !runId || !workflowFile || !issueNumber) {
    console.error("::warning::Missing GITHUB_REPOSITORY, GITHUB_RUN_ID, WORKFLOW_FILE or ISSUE_NUMBER; skipping nightly failure alert.");
    process.exit(0);
  }

  const runsResp = ghApi(
    `repos/${repo}/actions/workflows/${workflowFile}/runs?event=schedule&per_page=50`
  );
  const runs = Array.isArray(runsResp?.workflow_runs) ? runsResp.workflow_runs : [];
  const sortedRuns = [...runs].sort((a, b) => (b.run_number || 0) - (a.run_number || 0));
  const currentRun = sortedRuns.find((r) => String(r.id) === runId);

  const failedConclusions = new Set([
    "failure",
    "timed_out",
    "startup_failure",
    "action_required",
  ]);

  let streak = 1; // Current run failed (`if: failure()`).
  for (const run of sortedRuns) {
    if (String(run.id) === runId) continue;
    if (currentRun && (run.run_number || 0) >= (currentRun.run_number || 0)) continue;
    if (run.status !== "completed") continue;
    if (run.conclusion === "cancelled" || run.conclusion === "skipped") continue;
    if (failedConclusions.has(run.conclusion)) {
      streak += 1;
    } else {
      break;
    }
  }

  const issue = ghApi(`repos/${repo}/issues/${issueNumber}`);
  const isClosed = issue?.state === "closed";

  if (streak < threshold && !isClosed) {
    console.log(
      `Nightly failure streak is ${streak} (threshold ${threshold}) and #${issueNumber} is open; skipping alert.`
    );
    process.exit(0);
  }

  if (isClosed) {
    ghApi(`repos/${repo}/issues/${issueNumber}`, ["--method", "PATCH"], {
      state: "open",
    });
    console.log(`Reopened tracking issue #${issueNumber}.`);
  }

  const totalComments = Number(issue?.comments || 0);
  const alertName = `${workflowFile.replace(/\.ya?ml$/, "")}-alert`;
  const marker = `<!-- ${alertName}`;
  let alreadyCommented = false;
  if (totalComments > 0) {
    const lastPage = Math.max(1, Math.ceil(totalComments / 100));
    const latestComments = ghApi(
      `repos/${repo}/issues/${issueNumber}/comments?per_page=100&page=${lastPage}`
    );
    alreadyCommented = hasAlertComment(latestComments, marker, runId, runUrl, todayUtc);
    if (!alreadyCommented && lastPage > 1) {
      const prevComments = ghApi(
        `repos/${repo}/issues/${issueNumber}/comments?per_page=100&page=${lastPage - 1}`
      );
      alreadyCommented = hasAlertComment(prevComments, marker, runId, runUrl, todayUtc);
    }
  }

  if (alreadyCommented) {
    console.log(
      `Alert already posted on #${issueNumber} for run ${runId} or UTC date ${todayUtc}; skipping comment.`
    );
    process.exit(0);
  }

  const plural = streak === 1 ? "failure" : "failures";
  const commentBody = [
    `<!-- ${alertName} date=${todayUtc} run=${runId} -->`,
    `Nightly \`${workflowFile}\` scheduled check failed (**${streak}** consecutive scheduled ${plural}).`,
    "",
    `- **Run:** ${runUrl}`,
    `- **Commit:** \`${sha}\``,
    `- **${upstreamName} revision:** \`${upstreamRevision}\``,
  ].join("\n");

  ghApi(`repos/${repo}/issues/${issueNumber}/comments`, ["--method", "POST"], {
    body: commentBody,
  });
  console.log(`Posted failure alert to #${issueNumber} (streak=${streak}).`);
} catch (err) {
  const detail = (err && (err.stderr || err.message)) || String(err);
  console.error(
    `::warning::Nightly failure alerting skipped due to API error: ${String(detail).replace(/\s+/g, " ").trim()}`
  );
  process.exit(0);
}
