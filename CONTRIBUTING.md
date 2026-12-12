# Contributing to Gnostic

Use a GitHub issue to record the outcome, scope, and validation. Use the
Gnostic Roadmap fields for status and priority, and GitHub’s issue links for
parents and dependencies. [Repository instructions](AGENTS.md)

Create a branch from `main` in an isolated worktree. Use the pinned development
container through the repository’s Make targets. For a focused check, run
`make test-one FILTER=YourSuite`. Run `make verify` before asking for review,
along with the smoke targets for the affected entry points.

Open the pull request against `main`. Record verification results in the
pull request and the owning issue. Check the full change against the
review-required criteria. The hosted path check flags common changes that
need independent review and owner approval.
