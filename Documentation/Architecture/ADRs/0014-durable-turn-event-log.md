# ADR 0014 — Durable Turn event log

## Status

Accepted. Owning issue:
[GNO-PLAT-P8 #461](https://github.com/phynics/Gnostic/issues/461), under the
experimentation-platform umbrella
[Epic #438](https://github.com/phynics/Gnostic/issues/438). Builds on
[ADR 0008](0008-runtime-created-timeline-durability.md), which deferred
serve-restart durability.

This record delivers the **Gnostic-owned Turn event log** and its crash
recovery. It does not deliver backend transcript durability or a file-backed
`TimelineRuntimeRepository`; both remain tracked by the follow-up issues named
under [Consequences](#consequences). The first module adopters, the Atlas and
Context stores, land under [#532](https://github.com/phynics/Gnostic/issues/532).
Retention, the reconsideration trigger this record named, lands under
[#533](https://github.com/phynics/Gnostic/issues/533).

## Context

ADR 0008 keeps runtime-created Timelines **process-scoped**. The per-turn
update and replay store
(`Sources/GnosticCore/Runtime/AscendantTurnUpdateStore.swift`) lives only for
the serve lifetime: `start`, `append`, and `finish` mutate an in-memory actor,
so a serve restart loses every identified Turn's bounded replay ledger.

The P8 outcome is that "long-horizon runs survive restarts and crashes". Three
consumers need that durability through one mechanism:

1. **Crash recovery.** A restarted serve should replay the bounded updates it
   journaled instead of presenting an empty ledger.
2. **Replay input.** The P4 trace/replay kit already replays a Run against a
   recorded tape. A restarted Run should reconstruct a partial tape rather
   than start over.
3. **Experiment analysis.** Modules (Atlas, Context) need one shared
   persistence interface instead of one per module store.

The kernel must not gain a backend, a database, or the platform kit to get
this. ADR 0013 keeps `GnosticCore` below `GnosticKit` and free of module
dependencies.

## Decision

### One append-only log primitive

`AppendOnlyEventLog<Payload>` (`Sources/GnosticEventLog/`) is a
`Sendable`, stateless value. It stores one self-framed record per line:

```text
<fnv1a64-hex> <unix-milliseconds> <utf8-json>\n
```

`append` opens, seeks to the end, writes, flushes, and closes per call, so the
value is safe to hold from any actor. Only one writer may use the file at a
time. Since #856, `append` first removes a final line without a newline, and
removes its own frame if the write or the flush fails. `recover` verifies each record. Because
the format is append-only and self-framing, a crash can only tear the final
record: recovery returns every valid record before the first unreadable one and
truncates the file to the valid prefix.

`scan` shares `recover`'s decode walk and returns the valid records plus an
optional `EventLogTail` that classifies the first unreadable record as `torn`
(an unterminated or final record) or `corrupt` (damage before the end). It
never truncates or creates the file. `recover` is `scan` plus a truncation of
the reported valid prefix, so the writer-owned recovery and a read-only reader
cannot diverge.

The primitive owns no Gnostic type. Any layer that can define a `Codable`,
`Sendable`, `Equatable` payload persists through it.

### Kernel adopter: the identified Turn ledger

`AscendantTurnUpdateStore` gains an optional journal of `TurnEventRecord`
(`started(messageDigest:)`, `update(AscendantTurnUpdate)`, `finished`).
`enableDurability(at:)` recovers the records and rebuilds the same bounded
ledger — including compaction — that the live process held. Journaling writes
after the in-memory mutation, so a journal failure never corrupts live state.

### Retention: size-bounded checkpoint compaction

The log is bounded by size. `AscendantTurnUpdateStore` takes `maxJournalBytes`
(default 4 MiB; `--turn-log-max-bytes`; `0` disables compaction). Once the
journal exceeds the bound, the store replaces it with one checkpoint record per
retained Turn. Each checkpoint carries the state recovery would rebuild from
the `started`/`update`/`finished` records it supersedes — message digest, next
sequence, bounded updates, and the compacted, terminal, and finished flags — so
a restart sees the same ledger.

Compaction never drops a prefix. The Turn ledger rebuilds an accumulated
assistant-text snapshot from the ordered prefix, so deleting the oldest records
would change recovery; a checkpoint preserves it. `AppendOnlyEventLog.replaceAll`
writes the replacement to a temporary sibling, flushes it, and renames it over
the log, so a crash leaves either the previous log or the complete replacement.
The rewrite is skipped when it would not shrink the file.

### Durability is opt-in

The default `gnostic serve` path is unchanged. Durability turns on only when a
log location is configured: `--turn-log <path>`, else a state directory in
`GNOSTIC_STATE_HOME` (`turn-events-v1.jsonl`). With neither, the store stays
in-memory, exactly as ADR 0008 describes.

### Operator inspection

`gnostic turn-log` is a read-only operator view of the configured log
([#534](https://github.com/phynics/Gnostic/issues/534)). It resolves the same
location as `serve` through one shared `TurnLogLocation`, lists the journaled
turns grouped by Timeline and client turn id, verifies record checksums
through `scan`, and reports a torn or corrupt tail. It exits 2 when a tail is
present and never writes to the log; the writer-owned `recover` keeps the
truncation responsibility.

### Kit adopter: the Run tape

`ExperimentTraceJournal` wraps the same log for `ExperimentTraceEvent`.
`ExperimentTraceRecorder.enableJournal(at:)` recovers a partial tape and
continues its current Turn, so a crashed Run resumes recording instead of
overwriting it.

### Module adopters: the Atlas and Context stores

Issue [#532](https://github.com/phynics/Gnostic/issues/532) adopts the same
primitive in the first two modules named by ADR 0013.
`InMemoryAtlasStore` journals `AtlasStoreEvent` (`registered`, `appended`,
`accepted`) and `InMemoryContextStore` journals `ContextStoreEvent`
(`inserted`, `checkpointCandidate`, `activeCheckpoint`, `projectionRevision`,
`removedAll`). Each store gains `enableDurability(at:)`, which recovers the
valid prefix and replays it through the store's own mutation path before the
journal is installed. Journaling stays opt-in and writes after the in-memory
mutation, so both module stores share one recovery shape with the kernel
adopter.

### Privacy

The journal stores bounded update payloads and the prompt **digest**, never
prompt text. Conflict detection on replay still works, and no conversation
content is written at rest by this decision.

The module journals persist derived module state (Atlas report content,
Context node bodies) that the store already holds for the process, never
conversation transcripts. Module durability is opt-in at the store API: a
process that never calls `enableDurability(at:)` writes no module content at
rest.

### Boundary

This decision does **not** make backend transcripts survive a restart. A
restarted serve still cannot resume a runtime-created Timeline's backend
session, per ADR 0008. Closing that gap needs a durable
`TimelineRuntimeRepository`, which owns admission, tool intents and results,
quarantine, summaries, and cascade delete.

## Rejected alternatives

- **A file-backed `TimelineRuntimeRepository` now.** The PositronicKit
  `TimelineRuntimeRepository` protocol combines persistence with the message
  store. Implementing it faithfully means admission, tool intent/result
  capture, quarantine, summaries, and cascade delete — a large, high-risk
  change that would not fit one reviewable increment. Deferred to its own
  issue.
- **Segment rotation with oldest-segment deletion.** The Turn ledger rebuilds a
  cumulative compaction snapshot from the ordered prefix, so dropping the
  oldest records changes the recovered replay. Checkpoint compaction preserves
  it.
- **Age-only retention.** A high-write node can fill the disk inside the
  window; size is the disk guard. Age remains a possible second dimension if
  operators need it.
- **A separate snapshot file plus journal truncation.** Two-file atomicity is
  hard; a crash between the snapshot and the truncation double-applies updates,
  which carry no dedup sequence.
- **A new `turn-events-v2` file format.** The `.checkpoint` event is additive;
  a same-cycle format bump adds migration cost for no wire gain.
- **Always-on durability.** It would change the default serve path, create
  state for operators who did not ask for it, and couple a write to every
  Turn. Opt-in keeps the default behavior identical to ADR 0008.
- **SHA-256 framing.** The kernel would need the kit's `ExperimentDigest` or a
  crypto dependency to get it. The checksum exists to detect a torn or corrupt
  tail, not to prove authenticity; FNV-1a 64 is enough and adds no dependency.
- **Persist prompt text.** It would put conversation content at rest and
  widen the privacy surface for no gain. The digest is enough for conflict
  detection.
- **A database (SQLite and friends).** It adds a system dependency and a
  schema-migration burden to the kernel for a bounded append-only case.
- **Per-module persistence.** Atlas and Context would each grow a private
  file format and recovery path. One shared interface keeps module stores
  consistent and testable.

## Consequences

- A restarted serve replays journaled identified Turns, including their
  compaction and message digest. The Turn ledger (`AscendantTurnUpdateStore`)
  is the one admission authority: the coordinator asks it to admit a
  `clientTurnID` before any backend work is enqueued. A recovered successful
  Turn replays with `replayed: true`; the same message replays and a different
  message conflicts. A recovered Turn with no terminal record, a failed Turn,
  or a successful Turn whose bounded outcome text was truncated answers
  `replayUnavailable`. An admitted identity never reruns, including after its
  retained outcome is evicted or the journal is compacted.
- The journal records a terminal `outcome` for each identified Turn. The
  record is additive, so a binary without it treats the record as a corrupt
  tail, as with checkpoints. A failed Turn stores no failure detail.
- A crashed experiment Run resumes its tape from the last durable event.
- A partial or torn final record costs at most that record; recovery truncates
  it and keeps the valid prefix.
- Operators can inspect the journal with `gnostic turn-log`, which reports a
  torn or corrupt tail and leaves it for the writer-owned recovery to truncate.
- The kernel uses the package-internal `GnosticEventLog` target, which depends
  only on Foundation.
- The default in-memory serve path and the wire contract do not change.
- The durable Turn log is bounded by `maxJournalBytes` (default 4 MiB); it no
  longer grows with the serve lifetime. A checkpoint written by this version is
  not readable by an older binary, which treats it as a corrupt tail and
  truncates from it; the pre-1.0 state format makes no downgrade guarantee.
- The Atlas and Context module stores replay their journaled state on restart
  through the same primitive.
- Backend transcript durability and a file-backed `TimelineRuntimeRepository`
  remain open work.

## Reconsideration triggers

Reconsider when a durable `TimelineRuntimeRepository` lands, when a consumer
needs cross-restart backend transcript resume, when a second adopter needs the
same retention bound (extract a shared component then), when the log must
survive a downgrade to an older binary, or when the checksum must detect
tampering rather than torn writes.

## Fitness

This record is checked by `make verify`, `make docs-check`, and
`git diff --check`. The architecture fitness suite already scans `GnosticCore`
sources for forbidden imports. The files in `Sources/GnosticEventLog/` must
import only `Foundation`. The behavioral evidence is the focused test
suite: the primitive round-trips, truncates a torn tail, refuses a corrupt
middle record, and atomically replaces its contents; the store replays a
restarted ledger with compaction and digest intact, skips a start beyond its
live retention bound, and keeps its journal within `maxJournalBytes` while
recovering the same ledger. `ServeStateHomeTests` pins the compaction-bound
resolution. The CLI suites pin that `gnostic turn-log` resolves the same path as
`serve`, groups turns, and exits 2 on a tail. The module adoption adds recovery suites in
`GnosticPositronicAtlasTests` and `GnosticPositronicContextTests`. The default
serve path adds no file and no write.

## Links

- [GNO-PLAT-P8 #461 — durable Turn event log](https://github.com/phynics/Gnostic/issues/461)
- [Adopt the log in the Atlas and Context module stores #532](https://github.com/phynics/Gnostic/issues/532)
- [Define retention and rotation for the durable Turn event log #533](https://github.com/phynics/Gnostic/issues/533)
- [Epic #438 — experimentation platform](https://github.com/phynics/Gnostic/issues/438)
- [ADR 0008 — runtime-created Timeline durability](0008-runtime-created-timeline-durability.md)
- [ADR 0013 — experimentation platform layering](0013-experimentation-platform.md)
- [ADR 0005 — Core PositronicKit dependency boundary](0005-core-positronic-dependency-boundary.md)
