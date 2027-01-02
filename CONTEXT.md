# Gnostic domain constitution

This document is the canonical vocabulary for Gnostic. The relationships below
are Gnostic-owned unless a definition explicitly assigns ownership to a
backend.

## Node

A Node is one Gnostic host. It publishes one `protocolMajor`, owns the Timelines
created there, hosts Runtime instances, and advertises them, its newest Timelines,
and its Workspaces on Axoloty. It answers requests for its other Timelines too. A
Timeline keeps its owning Node for its lifetime.
Requests for a remote Timeline route to its owner, and requests for a Runtime
instance route to its hosting Node (ADR 0021).

## Runtime

A Runtime is a kind of harness, for example Claude Agent, Codex, or opencode.
It is not Gnostic identity. A Runtime instance is one configured install of a
Runtime kind on one Node. In v0.5, every Runtime uses the ACP v2 session
contract over stdio. A Runtime kind is identified by its ACP registry ID, or as
`local-command` with a launch fingerprint over the command, the arguments, and
the environment variable names, never their values or any secret.

A Runtime owns its identity and instructions (its own system prompt), model and
tool semantics, model context, compaction, caches, and its own lifecycle.
Gnostic connects to and orchestrates Runtimes. Every Runtime implements the
ACP v2 session surface without its JSON-RPC framing inside Gnostic (ADR 0019,
ADR 0021). Gnostic has no separate in-process Runtime kind.

## ACP Runtime

An ACP Runtime is a harness process that Gnostic controls through ACP v2
JSON-RPC over stdio. This repository contains no Runtime. Its test fixtures use
the same process boundary (ADR 0021).

## Runtime instance

A Runtime instance is one configured install of a Runtime kind on one Node. It
owns:

- its install and pinned version, or an executable override;
- its arguments, environment, and secrets;
- its authentication state;
- its advertised catalog of models and session config options;
- its default session configuration options and its permission policy;
- its process and its ACP v2 capabilities.

Clients choose a Runtime instance when they create a Timeline, and may override
its session configuration options for that Timeline. Two instances never share
mutable state or credentials. A Runtime instance has a Node-scoped ID. Its Node
advertises it together with its Runtime's ACP `initialize` capabilities,
verbatim, as discovery data. Each span records the instance's ID, version, and
launch fingerprint at its start (ADR 0018, ADR 0020, ADR 0021, #631).

The v0.5 release removes the in-process `positronic` and `letta` backend kinds
(ADR 0021, #611).

## Session record

A Session record is Gnostic's record of one Runtime session serving a Timeline,
one for each pair of Timeline and Runtime instance that has served it. It
holds:

- the Timeline, the Node, and the Runtime instance;
- the ACP `sessionId`;
- the exact `cwd` and `additionalDirectories` the session was set up with;
- the MCP servers it was given, by reference and never with credentials;
- `syncedThrough`, the last Turn the Runtime session has seen;
- its state: `live`, `resumable`, `lost`, or `ambiguous`.

It does not hold the session configuration options in effect. They are live
state of the Runtime (ADR 0021, #766).

A Session record makes a Timeline stick to its Runtime instance. A session is
resumed only with its original `cwd`. A Timeline returning to a Runtime
instance may resume its `resumable` session with its original `cwd`. A record
becomes `lost` when the Runtime definitively rejects resume or confirms
deletion, or when the operator explicitly abandons an ambiguous Session.
The journal distinguishes operator abandonment from confirmed loss. A transport or process failure that leaves the result unclear marks
the record `ambiguous`. Gnostic does not issue a new prompt or claim continuity
from that state. A Session that accepted no prompt has no context, so a new
one can replace it without a loss. A Project change opens a new Session record on the same
Timeline without synthetic context seeding. The Runtime session is never
Gnostic identity (ADR 0021).

## Session

A Session is one ACP session of a Runtime instance. In Gnostic's vocabulary it
is described by its Session record. A Session change does not change Timeline
identity or prove that model context continued.

## Timeline

A Timeline is Gnostic's primary work identity. A client creates it on one
owning Node and selects a Runtime instance to serve it. It is organized in
spans, with at most one open span at a time, and has one authoritative durable
journal on its owning Node. The journal records admitted foreground Turns and
other session updates within the open span (such as Runtime-emitted updates
outside a foreground Turn). Timeline identity is not
model context, execution, compaction, cache, or checkpoint state. A Runtime may
project a Timeline into its own state, but that projection cannot redefine or
erase Gnostic Timeline identity. A distinct Turn cannot start while another
foreground Turn is active. Cross-Runtime context handoff is deferred (ADR
0021).

## Timeline label

A Timeline label is a key and value on a Timeline. The `experiment` key is
reserved: it marks a Timeline that belongs to an outer experiment (ADR 0020).
No release implements labels yet. A manifest Timeline has only `flags`.

## Span

A span is the stretch of a Timeline served by one Session record. It records:

- its Session record, and through it the Runtime instance;
- the Runtime instance's ID, version, and launch fingerprint at its start;
- its first and last Turn;
- its Project and attached Workspaces;
- how it began: `new`, `resumed`, or `projectChanged`.

One Session record can serve several spans. Switching a Timeline to another
Runtime instance is an explicit Timeline operation that closes the open span
and opens a new one. A Turn never switches implicitly. Changing the Project
`cwd` opens a new Session record and span on the same Timeline (ADR 0021).

## Current operator

The current operator of a Timeline is the Runtime instance of its open span's
Session record. It replaces a stored, singular operator on the Timeline.

## Timeline record

The Timeline record is the Timeline's content. It is the durable, ordered
journal of Gnostic orchestration events and every ACP v2 update the Runtime
sent, as received, with its `_meta`, including kinds Gnostic does not recognize.
Each event has a format version, replay epoch, monotonic sequence number,
timestamp, and causal span. Folded entities and the latest Session view are
derived indexes that can be rebuilt from the journal. The owning Node syncs
events before dispatch or forwarding. A torn tail is truncated, a corrupt
committed prefix quarantines the Timeline as read-only, and an unknown format
version is rejected. A Timeline without a writable journal is not admitted as
a Timeline in v0.5. The record is not the model's context. It is separate from
the Turn event log, which keeps only a digest of each prompt but does store the
Runtime's updates (ADR 0021).

## Seeding

Seeding would give a Runtime session Turns it has not seen through its prompt.
Gnostic does not seed a new Session from the Timeline in v0.5. Cross-Runtime
seeding is deferred because ACP does not define history import and Timeline
events do not represent the model's full context (ADR 0021).

## Subagent

A subagent is a possible later form of child Timeline. Automatic subagent
lineage is deferred in v0.5 (ADR 0021). A later implementation may record the
parent Timeline, spawning Turn, Session record, and how the child arose:

- `delegation`: Gnostic ran a Turn on another Runtime instance;
- `agentSubagent`: the Runtime exposed its own subagent session
  (`subagent_update`);
- `fork`: the session was forked.

## Project

A Project names where a Runtime session starts: its `cwd`. Every Session record
has one. v0.5 supports a local Project at an operator-selected path or a clean,
Gnostic-managed scratch Project on the Runtime's Node. The operator selects the
path in the manifest, or a client selects one when it creates a Timeline, inside
folders the operator allows for that Runtime. A Project change starts
a new Session record on the same Timeline. Neither Project kind is a filesystem
sandbox (ADR 0021).

## Placement

Placement decides how a Session's Project and Workspaces reach its Runtime.
The Project supplies `cwd`, and attached Workspaces are delivered as tools
through the Gnostic gateway. The Runtime's own tools can reach any path allowed
to its operating-system user. Gnostic does not claim filesystem isolation
(ADR 0021).

## Workspace

A Workspace is a discoverable capability resource. It is not inherently a
filesystem. A Workspace may expose filesystem tools, but its identity,
advertisement, attachment relationship, and capabilities are not determined by
a filesystem implementation. In v0.5, a Workspace reaches a Session only as
tools of the Gnostic gateway. Root delivery is deferred (ADR 0021).

## Root

A root is a Workspace directory delivered to a Session as `cwd` or an
`additionalDirectories` entry. The Runtime's own file and shell tools use it
directly, so Gnostic's Workspace checks do not cover those calls. v0.5 does not
deliver Workspace roots. A Project supplies `cwd`; attached Workspaces use the
gateway (ADR 0021).

## Gnostic gateway

The Gnostic gateway is the MCP server Gnostic passes to a Session. It serves the
tools of the Workspaces attached to that Timeline and routes remote Workspace
calls over Axoloty. The gateway checks Timeline attachment for each call, and it
tells the Runtime which tools only read. It asks the client nothing (ADR 0023). The Workspace-owning Node checks the current Timeline attachment,
effective status, and tool membership before it invokes the provider (ADR 0021).
Transport selection follows the MCP-over-ACP, HTTP, then stdio order in ADR 0019
and uses only a transport the Runtime advertises. The ACP backend currently
provides an authenticated loopback HTTP server when the Runtime advertises
HTTP; it sends the endpoint and a per-Session bearer token in the ACP MCP server
configuration.

## Attachment intent

Attachment intent is the Node's durable statement that a Gnostic Timeline is
attached to a Workspace. Gnostic owns this intent and does not silently erase
it when a backend or resource is unavailable.

## Effective status

Effective status describes whether an intended Workspace attachment can be used
now through the Gnostic gateway. The only values are `available`, `unavailable`,
and `unsupported`. Effective status is derived runtime state, separate from
attachment intent.

## Turn

A Turn is a Timeline-addressed, admitted Gnostic operation. It consists of a
Gnostic-owned Turn envelope and ACP v2 prompt and update payloads. Model and
tool execution semantics belong to the Runtime. Gnostic allows at most one
active foreground Turn per Timeline. A distinct request while a Turn is active
is rejected before `session/prompt`; an identical `clientTurnID` retry returns
the existing Turn. A Turn is inserted when the Runtime accepts the user message
(`messageId`) and ends on the next `idle` update with a stop reason. Updates
outside a Turn belong to the Timeline's open span (ADR 0021).

## Turn envelope

The Turn envelope is the Gnostic-owned part of a Turn. It holds:

- the Timeline and the Session record that served the Turn;
- `clientTurnID`, admission, and replay;
- the active-Turn decision and prompt digest;
- the sequence number;
- the terminal outcome and failure code;
- `protocolMajor`;
- the ACP version tag.

It also correlates permission requests and their replies. The `clientTurnID`
conflict check hashes RFC 8785 canonical JSON of the prompt content blocks
plus the ACP version tag (ADR 0018).

## Turn payload

A Turn payload is ACP content carried verbatim inside the envelope: prompt
content blocks in the request, and session update objects in the Timeline
journal. Gnostic interprets only the fields its envelope duties need, and
journals unknown update kinds unchanged. In 0.5.x, ACP prompts are text-only
(owner decision D33, `Documentation/Compatibility/0.5.0.md`); the ADR 0018 §4
resource-link rule does not apply in 0.5.x, multimedia prompt support is
tracked in #731, and hosted frame capacity is tracked in #751.

## Turn update

A Turn update is the consumer projection of a Turn's ACP session updates. It is
a Gnostic-defined, bounded value (`TurnUpdate` in `GnosticProtocol`) that the
stable client returns from live observation and from replay by `clientTurnID`.
It is not the verbatim ACP payload; the journal holds that. A Node derives it
from the session updates it receives and keeps it only for replay.

- It carries the update kinds named by `TurnUpdateKind`: assistant text (in
  pieces of at most 800 bytes, or one compacted snapshot), thought text (in the
  same pieces, never part of the assistant text or the Turn's result), a plan
  (a bounded `TurnPlan` that replaces the plan with the same ID), tool call and
  tool state, permission state, and the terminal `completion`, `cancellation` or
  `error`. Other session updates, such as usage, `_meta` and unknown kinds, are in
  the journal but not in a Turn update (owner decision D32).
- Its `sequence` orders the updates of one Turn. A consumer's replay cursor is
  the highest sequence it has processed. Only a Node assigns a sequence.
- `gnostic acp` renders each Turn update back into ACP `session/update`
  notifications (agent message chunks, agent thought chunks, plan updates and
  tool call updates, with the sequence in `_meta`). An ACP client of
  `gnostic acp` therefore sees a rendered subset, not the Runtime's verbatim
  updates.

`Documentation/Compatibility/0.5.0.md` defines the reconnect procedure.

## Capability

A Runtime instance's capabilities are its Runtime's ACP `initialize`
capabilities, advertised verbatim as discovery data. The ACP adapter reads them
where the protocol requires it (ADR 0021).

Gnostic defines no capability names (ADR 0020 section 8, owner decision D31).
Amended 2027-01-02:

> Gnostic defines no capability names and no capability list. A Node advertises one contract
> revision, a number that only grows. It is information for clients. The answer of a Node to an
> operation is decisive: `unsupportedOperation` means that the Node does not serve it.

A Runtime instance advertises no Gnostic capability list. A provider offers a
client operation when it advertises at least one Runtime instance, and a client
reports a missing Runtime instance with its own error
(`runtimeInstanceUnavailable`, or `nodeUnavailable` for node diagnostics).
`Documentation/Compatibility/0.5.0.md` defines the rule.

## protocol major

`protocolMajor` identifies the incompatible Gnostic network contract carried by
an advertisement, request, result, stream, or replay update. A Node publishes
one major, and every direct operation revalidates compatibility.

## Regime

A Regime is the configuration a Run uses: its Runtime instance, session
configuration options, placement, and Workspaces. Comparing Regimes, including
two that differ only in Runtime instance, is a primary use of Gnostic. A Regime
is a vocabulary term and a Run record field, not a stored primitive (ADR 0020).

## Module

A Module is a compiled-in, statically selected experiment or capability that
extends a Regime. Every Module has an entry in the module registry with an
owning issue and a lifecycle status (`incubating`, `gated`, `promoted`,
`parked`, or `archived`). A Module may be an outer consumer or an inner
Runtime experiment. No research Module is required to build or run the v0.5
host (ADR 0021). This repository holds no Module now: every entry in the
registry is archived, and experiments live in their own projects (#795).

## Outer module

An outer module is an outer experiment: a Gnostic consumer that works with every
Runtime. It uses Gnostic's client surface to set up its test, and presents as
special Workspaces (its tools) and as Timelines labelled `experiment`, once labels
exist. It is not a host hook (ADR 0020).

## Inner module

An inner module is a research experiment that needs a model loop, such as
context projection or compaction. It is not part of the v0.5 host. A later
implementation may run it as an independent ACP Runtime process. Ouroboros
and Akasha are archived here and belong to a separate Runtime project (ADR 0016).

## Run

A Run is one execution of a scenario under one Regime. It produces a trace and
a result record that name the Regime and the Module versions used.

## Turn event log

A Turn event log is the append-only, crash-safe record of one identified
Turn's bounded updates. Gnostic owns one shared log primitive in the kernel;
a restarted store replays the valid prefix and truncates a torn tail.
In library fixtures the Turn update store's durability is opt-in, whereas
`gnostic serve` in v0.5 requires a writable state directory (`GNOSTIC_STATE_HOME`
or `--turn-log`) and does not fall back to an in-memory Timeline journal (ADR 0021).
The log stores bounded update payloads and a prompt digest,
never prompt text. The durable log is bounded by size: once it exceeds
`maxJournalBytes`, the store replaces it with one checkpoint per retained Turn,
which preserves the recovered ledger.

## Harness vocabulary

These terms belong to research designs, not to Gnostic identity or contracts.
Those designs are not required to build or run the v0.5 host (ADR 0021).

### Atlas

Atlas is an optional continuity and context architecture that supersedes
Narrative. It is archived (ADR 0004). Gnostic identity and routing do not
depend on it.

### Image

An Image is a persistent executable context file: plain model-readable
context that an inner module (Ouroboros) runs as its process image. Its source is
the model's context, not code. Harness types use the term Image. The
`.agent` file suffix and the `run-agent`, `spawn-agent`, and `exec-agent`
host-call names remain model-facing surface until a separate decision renames
them.

### Image invocation

An Image invocation is one run of a pinned Image revision with an ephemeral
input. It starts from a fresh context and does not carry a backend transcript
from an earlier invocation. Invocation input is not persisted unless the Image
itself writes it.

## Deprecated terms

Use the replacements below for new Gnostic identities, contracts, and
documentation. `make docs-check` checks active guides and the current
compatibility declaration. It allows historical decisions, migration
references, and exact compatibility keys. Keep old spellings where existing
files, supported commands, and their regression tests require them.

| Deprecated term | Use instead | Why (decision) |
| --- | --- | --- |
| Positronic Backend, reference Runtime | ACP Runtime | The in-process backend is removed in v0.5 (#611), and so is the standalone `gnostic-pk-runtime` (#883). |
| Backend kind `positronic`, backend kind `letta` | ACP Runtime instance | The in-process kinds are removed in v0.5 (#611). |
| Backend transcript (as Timeline history) | Timeline record | History that crossed the boundary is Gnostic-owned; model context stays backend-owned (ADR 0017). |
| Timeline runtime repository (`FileTimelineRuntimeRepository`) | Timeline record | Superseded with ADR 0015 once the in-process backend is removed. |
| Backend envelope model keys (`provider`, `endpoint`, `model`, `utilityModel`, `fastModel`, `apiKey`) | Session configuration options of the Runtime instance | Model choice belongs to the Runtime and is set through ACP session config options. |
| `extensions` (Positronic extension selection) | An outer consumer or a separate ACP Runtime | Research code is not required by the host (ADR 0021). |
| Positronic contribution (`PositronicContribution`) | ACP Runtime process | Every Runtime uses the ACP v2 stdio boundary (ADR 0021). |
| Backend hook, as a carrier for Modules in the host | Outer consumer or separate ACP Runtime | Research code has no mandatory host integration (ADR 0021). |
| Narrative | None | Atlas superseded it and is archived (ADR 0004, #908). |
| Ascendant | Timeline and Runtime instance | The Node owns a Timeline, and the client selects a Runtime instance to operate it (ADR 0020, ADR 0021). 0.7.0 removed the legacy manifest keys and command aliases (#1048). |
| Ascendant definition | Runtime instance defaults | ADR 0020, O1. |
| Ascendant Backend, Agent session | ACP Runtime, Session record | ADR 0018, ADR 0020, ADR 0021. |
| Ascendant private Timeline, Ascendant default Timeline | A Timeline created by the client | Runtime instances do not own Timelines (ADR 0018, ADR 0021). |
| `operatingAscendantID` | Current operator (the Runtime instance of the open span) | Timelines are sequences of spans (ADR 0018). |
| `TurnUpdateKind` as the Timeline's record of a Turn, `turn.text` as an advertised capability | The journal's verbatim ACP session updates, for the record | Gnostic no longer re-encodes ACP in the journal or advertises a capability list (ADR 0018, #629). `TurnUpdate` and `TurnUpdateKind` stay as the consumer projection (see Turn update). |
| Bounded legacy Agent terminology | Runtime and Timeline definitions | Gnostic owns no "Agent" term (ADR 0020). |
| Atlas, Image, Image invocation (as Gnostic primitives) | Harness vocabulary | Inner-module terms, not Gnostic primitives (ADR 0018). |
| `session/load`, "loaded" span | `session/resume` with `replayFrom`, "resumed" span | ACP v2 is the protocol baseline (ADR 0019). |
| Agent (Gnostic-owned), Agent definition | Timeline and Runtime instance | A harness carries its own identity and instructions (ADR 0020, ADR 0021). |
| Native Runtime, special-Node Runtime | ACP Runtime process | Every Runtime uses ACP v2 over stdio; no separate in-process Runtime kind exists (ADR 0021). |
| Gnostic harness agent | ACP Runtime | A Runtime is a separate ACP process, not a Gnostic Agent or special Node (ADR 0021). |
| Gnostic interoperability capability as an advertised list, `GnosticCapability`, `InteroperabilityCapability`, `missingCapability`, backend optional capability | The Runtime instance's ACP `initialize` capabilities, as discovery data | The Node advertises no capability list and Gnostic defines no capability names (ADR 0020; removed in #723). Amended 2027-01-02: Gnostic defines no capability names and no capability list. A Node advertises one contract revision, a number that only grows. It is information for clients. The answer of a Node to an operation is decisive: `unsupportedOperation` means that the Node does not serve it. A missing Runtime instance is `runtimeInstanceUnavailable`; see Capability. |
| `ACPProfile`, `gnostic acp profiles` | Runtime instances and their Timelines | ADR 0020, O7. Removed in 0.7.0 (#1048). |
