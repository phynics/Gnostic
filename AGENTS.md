# Agent instructions for Gnostic

GitHub Issues and the `Gnostic Roadmap` project are the planning record. Keep
issue, checklist, dependency, pull request, and Roadmap state aligned.
Use Roadmap fields for status and priority. Use native issue links for
parents and dependencies. Record rationale and evidence in issue prose.

Use [`CONTEXT.md`](CONTEXT.md) for domain terms. Read the
[`architecture index`](Documentation/Architecture/README.md) before changing a
domain or package boundary. It links accepted decisions and exception rules.

## Start work

Before material work:

1. Inspect the owning issue, related open and recently closed issues, merged
   pull requests, and the Roadmap.
2. Confirm that the work is not complete, superseded, or owned elsewhere.
3. Record the plan, pre-change evidence, dependencies, and validation commands
   in the owning issue. For a new or changed capability, also answer the
   [design review criteria](Documentation/Architecture/README.md#design-review-criteria).
4. Move the issue and its active epic to `In progress`.

Material work includes behavior, contracts, schemas, dependencies,
architecture, and design decisions. Give it one owning issue and one isolated
worktree. Use the current checkout only for a mechanical, one-issue diff that
changes no behavior or contract.

Do not commit plans, specifications, ticket copies, or planning directories.
Name branches `codex/<issue>-<short-description>`. Keep unrelated changes out.
Use Conventional Commits.

Before each commit or push, run `pwd` and `git branch --show-current`. Then
inspect staged and unstaged changes. Stage only confirmed paths.

Open pull requests against `main`. Create at most one pull request per
increment.

## Produce evidence

- **Feature or bug:** Observe a failing behavioral test at the public seam.
  Implement the smallest vertical slice. Keep the regression test.
- **Refactor:** Record characterization evidence first. Preserve the same
  public behavior.
- **Architecture or contract:** Record the invariant, rejected alternative,
  dependency impact, and fitness check in the owning issue.
- **Manifest, dependency, or build:** Prove resolution and build compatibility.
  Exercise the affected smoke path. Record external blockers.
- **Documentation or workflow:** Check links, commands, identifiers, and
  schemas where practical. Record expected failures before correction. Do not
  invent a behavioral red test for prose-only work.

## Validate

Run the narrowest applicable checks and the full gate before review:

| Change area | Required evidence |
| --- | --- |
| GnosticCore behavior | `make verify`, then the relevant smoke scenario |
| ACP or Turn behavior | `make verify`, `make runner-smoke`, and `make acp-smoke` when the ACP seam changes |
| Manifest or CLI | `make verify`, focused migration or configuration tests, and `make runner-smoke` when startup or routing changes |
| Container, Makefile, toolchain, or system dependency | `make container-smoke` plus the affected gate |
| Public API of `GnosticProtocol` or `GnosticClient` | `make api-check` (also part of `make verify`); after a deliberate change, `make api-update` |
| Documentation or architecture | `make docs-check`, `make verify`, and `git diff --check` |
| Dependency resolution | `make resolve`, `make verify`, and the relevant smoke scenario |

Use repository targets instead of native host Swift commands. `make verify`
must fail when no tests execute. Broker-backed tests use the container's
deterministic Mosquitto service. Add focused checks for risks named by the issue
or reviewer.

The `verify` workflow runs `make container-smoke`, `make verify`,
`make runner-smoke`, and `make acp-smoke` for pull requests and pushes to
`main`. It uses the same `.devcontainer/Dockerfile` image as local validation.
Run local checks before opening a pull request. Treat the workflow as a
backstop, not as a substitute for local evidence.

## Parallel worktrees and containerized verification

Use one isolated worktree per material issue. The default SwiftPM build path is
keyed by the canonical worktree path, Swift toolchain, target platform, build
system, and configuration. Keep each worktree on its default `BUILD_DIR`; never
point independent worktrees at the same writable build directory. SwiftPM
dependency downloads may share `SPM_CACHE_DIR`.

Run Swift builds and tests with Makefile targets through the supported pinned
development container. Do not run host Swift commands. If Podman or Docker is
unavailable, report the blocker and wait for the supported runtime; do not
switch silently to an unpinned host toolchain. The runner binds writable build
artifacts to the current worktree, matches the host UID/GID, reuses an unchanged
image, and stops/removes a container when its command reaches
`CONTAINER_TIMEOUT` (3600 seconds by default).

After a change, start with the narrowest focused tests. For example:

```sh
make test-one FILTER='GnosticSomeTests'
make test-one-repeat FILTER='GnosticSomeTests' N=5
make test-one FILTER='PresenceOrderTests' TEST_SETUP=unit
```

Focused runs preserve warnings-as-errors, run serially, fail when the filter
selects no tests, and write diagnostics to `.testing/focused-*.log`. Set `TEST_SETUP=unit` only for filters that require no broker, ACP fixture,
or executable paths. The default setup remains available for all filters.
Follow focused tests with the applicable full gate and smoke checks before review:

```sh
make verify
make container-smoke
make runner-smoke
make acp-smoke
```

`make verify` is the full Swift and documentation gate. Run smoke targets when
the change affects container execution, startup, or routing; the complete PR
gate runs all four commands above. Do not run multiple full verifications while
host CPU or memory is saturated. Report the exact verification commands and
keep failure logs for review.

The runner locks the resolved build directory. Treat a locked directory as
owned state: do not delete it manually or disable its lock. The default wait is
bounded by `BUILD_LOCK_TIMEOUT` (1800 seconds). Investigate a long wait and
check the reported lock owner before retrying. `make clean` removes only the
current worktree's build directory under that same lock.

## Manage dependencies and exceptions

Pin committed dependencies to released semantic versions. A merged upstream
API may use a temporary exact revision only when the issue records the reason
and replacement condition.

Use local-path dependencies only during uncommitted development. Record their
rationale and replacement in the issue. Remove them before review.

Follow the architecture index for exception rules. Record approved exceptions
in [`exceptions.json`](Documentation/Architecture/exceptions.json). Require
independent review for each exception.

## Review and finish

The review scope check flags paths that require independent review. Apply the
criteria below to the full diff and record the review and owner approval in the
owning issue when required.

Review is risk-based. A pull request is **review-required** when it changes
any of these:

- a public contract: a public symbol of a library product, a `gnostic`
  command or option, the wire protocol, a capability, or the manifest schema.
  Once 0.6.0 declares the stable products, only their public symbols count.
  `make verify` fails on an unreviewed change to the public API of
  `GnosticProtocol` and `GnosticClient`. A pull request that changes
  `Documentation/Compatibility/API/` is review-required. Regenerate the
  baseline with `make api-update`; see
  [`Documentation/Compatibility/API/README.md`](Documentation/Compatibility/API/README.md);
- a persistence format or durable-state behavior;
- a dependency or its pin;
- an architecture decision or exception.

Before a review-required pull request merges:

1. An independent reviewer with fresh context, such as a separate agent run,
   reviews the issue, constitutional documents, exception policy, production
   diff, tests, and evidence. It reports each finding as Critical, Important,
   or Minor, with a failure scenario. It applies the
   [design review criteria](Documentation/Architecture/README.md#design-review-criteria).
2. Fix every verified Critical or Important finding, or record an explicit
   acceptance rationale.
3. Record the findings and dispositions in the owning issue.
4. The owner approves the merge.

Any other pull request merges on green required checks. Don't skip review by
splitting a review-required change into smaller pull requests.

Use `Backlog -> Ready -> In progress -> In review -> Done`. The owner can
enable `.github/workflows/roadmap-sync.yml` by storing a classic GitHub token
with the `project` scope as `ROADMAP_PROJECT_TOKEN`. The workflow runs code
from the default branch. It adds new issues to `Backlog`, resets reopened
`Done` issues to `Backlog` (or `In review` when they have an eligible linked
pull request), and moves closed issues to `Done`.

`roadmap-pr-signal.yml` signals when a pull request to `main` is opened,
marked ready for review, reopened, edited, or updated with a push. A push
gets a fresh signal if it makes an older run stale. The signal declares no token
permissions and runs a static command. The default-branch workflow verifies
the signal and looks up the current pull request and GitHub closing links
before moving linked open issues to `In review`. The pull request must be
open, non-draft, and from the same repository. Handle other pull requests
manually, including ones with merge conflicts that prevent the signal from
running. Move `Ready` and `In progress` manually. Continue manual board
updates until live rollout is verified. Keep each issue's checklist,
dependencies, and Roadmap item aligned.

After required checks pass and the pull request merges:

1. Record the delivery summary, merge commit, and command outcomes. For a
   review-required pull request, also record the reviewer context and the
   finding dispositions.
2. Update the parent epic checklist, dependencies, and blockers.
3. Close the issue (which moves its Roadmap item to `Done` once
   `ROADMAP_PROJECT_TOKEN` is configured, or move it manually otherwise).
4. Remove the worktree.

Set the epic to `Ready` when no child issue is active. Otherwise, keep it `In
progress` and name the active child.

## Follow Swift and architecture conventions

Use Swift 6 concurrency deliberately. Make ownership and actor isolation
explicit. Add `Sendable` where values cross isolation boundaries.

Suppress a compiler diagnostic only at the smallest scope with `@diagnose`
(SE-0522), never with a module-wide or compiler-flag suppression. A `@diagnose`
must name the diagnostic and the reason in a comment and record the owning
issue and a reconsideration condition in that issue. An unowned `@diagnose` is
a defect; prefer fixing the diagnostic. This is the diagnostic-level companion
to the architecture exception policy.

Use Swift Testing with `import Testing`, `@Test`, `#expect`, and `#require`.
Do not use XCTest. Use ErrorKit-compatible structured errors at public
boundaries.

Keep Axoloty free of Gnostic, Workspace, filesystem, and tool types. Axoloty
provides discovery and routing between Gnostic Nodes. Every Runtime is a
separate process that uses ACP v2 over stdio. This repository contains no
Runtime and has no PositronicKit dependency (#883). Keep Gnostic-owned contracts
free of the types of any Runtime implementation. Build an experiment that needs a
model loop as an independent ACP Runtime process. Build other experiments as
Gnostic consumers that work with every Runtime (ADR 0021). Keep both outside this
repository (#795).

Use ADR 0021 as the architecture contract for 0.5 and 0.6. Read its supersession map
before treating ADRs 0017–0020 as current guidance.

Update the owning issue and architecture record when an accepted decision or
exception changes.
