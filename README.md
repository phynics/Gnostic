# Gnostic

Gnostic hosts Runtime processes and exposes Timeline orchestration over
Axoloty. Every Runtime is a separate process that uses ACP v2 over stdio. This
repository contains no Runtime. The current release is `0.6.0`
([#930](https://github.com/phynics/Gnostic/issues/930)). The 0.5.0 line stopped at
`0.5.0-rc.1`.

The [0.7.0 compatibility page](Documentation/Compatibility/0.7.0.md) lists the
changes in development after `0.6.0`.

The [0.6.0 compatibility declaration](Documentation/Compatibility/0.6.0.md)
records what changes from `0.5.0-rc.1`. The
[0.5.0 compatibility declaration](Documentation/Compatibility/0.5.0.md) is its
base contract and records what changes from 0.4.2. It is a source-breaking minor for Swift
consumers: public types moved into new library products. It is wire-breaking
from 0.4.2 and migrates operator configuration without converting execution
history. The
[0.4.2 compatibility declaration](Documentation/Compatibility/0.4.2.md)
records the load-time cancellation-shield fix. The
[0.4.1 declaration](Documentation/Compatibility/0.4.1.md) records the
deployment-target fix. The
[0.4.0 declaration](Documentation/Compatibility/0.4.0.md) lists the public
consumer clients. The [0.3.0 declaration](Documentation/Compatibility/0.3.0.md)
remains authoritative for the protocol, manifest, and intentional 0.2 breaks.
The pre-reset configuration migrations were retired after 0.4 (ADR 0003
amendment): migrate an older file with Gnostic 0.4 first.

## Start a Node

Build the package with the repository targets:

```sh
make resolve
make build
```

Create and validate a Node manifest:

```sh
gnostic config init
gnostic config validate
gnostic config show --json
```

The default manifest lives at `~/.gnostic/config.json`. Use `--config PATH` or
`GNOSTIC_CONFIG` to select another file. `GNOSTIC_TRANSPORT`,
`GNOSTIC_MQTT_HOST`, `GNOSTIC_MQTT_PORT`, and `GNOSTIC_MQTT_NAMESPACE` override
the broker values when a command reads the manifest.

A permission request that nobody answers ends after 120 seconds, and the Runtime
gets no approval. To change the limit, set `permissionTimeoutSeconds` in the
manifest's `node` object to a whole number from 1 to 3600, then restart the Node.

Nodes and clients find each other through a Zenoh router. Start one on the
address that the manifest names (`127.0.0.1:7447` by default):

```sh
zenohd --no-multicast-scouting -l tcp/127.0.0.1:7447
```

Zenoh has no credentials in Gnostic, so keep the router on a trusted network. To
use an MQTT broker, run `gnostic config broker set --transport mqtt`. See
[transport selection](Documentation/Compatibility/0.5.0.md#transport-selection)
for the settings and limits.

Configure an ACP Runtime command and its arguments, then start the Node. The
Runtime owns its model and provider selection:

```sh
gnostic config backend set <runtime-uuid> command /path/to/acp-runtime
gnostic config backend set <runtime-uuid> args '["--stdio"]'
gnostic config validate
GNOSTIC_STATE_HOME=~/.local/state/gnostic gnostic serve
```

Use `--transport`, `--host`, `--port`, and `--namespace` for one serve process without
changing the manifest.

## Manage resources

The CLI manages Runtime instances, Timelines, and Workspaces in the manifest.
Use `gnostic config runtime-instance` to manage Runtime instances. Resource
updates preserve IDs and validate references before writing:

```sh
gnostic config runtime-instance add --name "Research"
gnostic config timeline add --title "Research notes"
```

Workspace entries require a matching local Workspace adapter in the host. The
default `gnostic` CLI build registers one kind, `filesystem`, so its fresh
configuration leaves `workspaces` empty until you add an entry.

The `filesystem` kind serves a local directory as a read-only Workspace. Add one
with its absolute path:

```sh
gnostic config workspace add "Project files" --uri /srv/project
```

The command writes this entry to the manifest:

```json
{
  "id": "00000000-0000-4000-8000-000000000001",
  "kind": "filesystem",
  "name": "Project files",
  "uri": "/srv/project"
}
```

- `uri` is required and names the root. Use an absolute path or a `file:` URL.
  `gnostic serve` fails to start when the root is missing or is not a
  directory.
- The Workspace advertises two tools: `list_directory` and `read_file`. Each
  takes a Workspace-relative `path`; `list_directory` also accepts none for the
  root. `read_file` also takes a byte `offset` and a `limit`. There are no write
  tools.
- Gnostic asks no question before a read. Attaching the Workspace is the consent,
  so everything in it can reach the model provider, including files such as `.env`.
  Share the smallest folder that the agent needs. The Runtime can still ask by its
  own rules. Gnostic tells it that both tools only read.
- The Workspace Node accepts calls only from the Node that owns the Timeline, but it
  identifies Nodes by their Axoloty source ID, which is not a credential. Broker
  access is the trust boundary: give it only to Nodes that may read the root.
- The Workspace's `uri`, including the root's absolute path, is advertised to
  every Node on the broker. Choose a root whose path you are willing to share.
- A tool cannot leave the root. The adapter rejects absolute paths, `..`
  components, and any path whose real location, after following symlinks, is
  not inside the root. A symlink that stays inside the root works. A failure
  comes back as a failed tool result and does not name paths outside the root.
- One result holds up to 65,536 bytes of text. A result that is cut ends with a
  `[truncated: ...]` line. For `read_file`, that line gives the offset to continue
  with, the file size and the modification time, so an agent can read a whole file
  and notice a change between two reads. `read_file` returns UTF-8 text only.
  `list_directory` can't continue: it shows the first names of a very large
  directory, in sorted order among at most 4,096 entries.
- The adapter does not sandbox a Runtime process. A Runtime keeps whatever file
  access its operating-system user has.

To keep folders out of every Workspace, list them in the manifest's `node` object:

```json
"cordonedPaths": ["/home/me/.ssh", "/srv/private"]
```

The Node does not start with a Workspace that is one of these paths, lies inside one,
or contains one. Links are followed, and a path does not have to exist yet. If a folder
is mounted in two places, such as with a bind mount, list both paths. `gnostic
config validate` shows a refused Workspace, and `config workspace add` and `update`
refuse it. Restart the Node after a change. The list does not limit where a Runtime
starts or what its own tools reach ([ADR 0023](Documentation/Architecture/ADRs/0023-permission-model.md)).

Inspect the objects that a running Node advertises:

```sh
gnostic inspect list
gnostic inspect list --type runtime-instance
gnostic inspect object 00000000-0000-0000-0000-000000000000
```

The object inspection command requires an advertised object UUID. Workspace
tool calls use Axoloty's unary `me.atkn.gnostic.workspace.invoke` operation.
Gnostic does not expose direct file APIs for remote Workspaces.

Read payload-free live runtime state from a running Node. These commands use
the `me.atkn.gnostic.diagnostics.node`, `me.atkn.gnostic.diagnostics.runtimeInstance`,
and `me.atkn.gnostic.diagnostics.timeline` operations. A provider offers them
when it advertises at least one Runtime instance:

```sh
gnostic inspect node
gnostic inspect runtime-instance 00000000-0000-0000-0000-000000000000
gnostic inspect timeline 00000000-0000-0000-0000-000000000000
gnostic inspect events
```

`gnostic inspect node`, `gnostic inspect runtime-instance`, and `gnostic inspect
timeline` report backend health and quarantine, in-flight and completed Turn
counts, Workspace effective status, and observer drain statistics. They never
print a Turn body or a secret value. `gnostic inspect events` renders the
bounded raw wire-event stream as envelopes with a payload byte count; it never
prints the payload. `gnostic inspect timeline` also prints the Timeline's latest
Session recovery state (`live`, `resumable`, `lost`, or `ambiguous`), whether a
prior Session's context was lost, and a payload-free explanation. A `live` state
is the last state the journal confirmed, not a verified Runtime connection; an
`ambiguous` state blocks prompts and Session creation for that Timeline. Every
command supports `--format json`. Every `inspect` command also accepts
`--config PATH`, which resolves the broker from the same manifest that
`gnostic serve --config PATH` reads.

`gnostic config validate` reports every problem with its manifest path and a
remediation hint, and exits non-zero when the manifest is invalid. Every
mutating `config` subcommand accepts `--dry-run`, which prints a redacted diff
of the resulting manifest and writes nothing.

Run the offline diagnostics before starting the Node. `gnostic doctor` checks
the manifest, backend-specific Runtime configuration, missing secrets, and
Workspace paths. ACP Runtime model selection stays in the Runtime
configuration. Add `--online` to also check broker reachability and the
protocol major:

```sh
gnostic doctor
gnostic doctor --format json
gnostic doctor --online
```

`gnostic doctor` exits non-zero when any check is an error; warnings do not
fail the command. The `--format human|json` option is shared by `inspect`,
`config validate`, and `doctor`.

## Inspect the durable Turn event log

When `gnostic serve` runs with a durable Turn log (`--turn-log` or
`GNOSTIC_STATE_HOME`), `gnostic turn-log` reads it without changing it. The
command lists journaled turns grouped by Timeline and client turn id, verifies
each record checksum, and reports a torn or corrupt tail:

```sh
gnostic turn-log
gnostic turn-log --turn-log /var/lib/gnostic/turn-events-v1.jsonl
gnostic turn-log --format json
```

`gnostic turn-log` resolves the same path as `serve`: an explicit `--turn-log`,
else `GNOSTIC_STATE_HOME/turn-events-v1.jsonl`. With neither it reports that no
log is configured. It exits `2` when it finds a torn or corrupt tail and leaves
the tail in place; the writer-owned recovery truncates it on the next `serve`.

## Use the consumer session facade

External clients that connect, discover, and read the catalog programmatically
use `GnosticConsumerSession` from the `GnosticClient` library. The facade owns
the broker connection and a `NetworkCatalog`, so a consumer never imports the
CLI executable and never builds the generic Axoloty host objects.

```swift
import GnosticClient
import GnosticProtocol

let session = try GnosticConsumerSession(
    broker: GnosticBrokerSettings(
        host: "127.0.0.1",
        port: 7447,
        namespace: "gnostic",
        transport: .zenoh,
        username: nil,
        password: nil
    ),
    identityName: "my-client",
    connectTimeout: .seconds(5),
    discoverTimeout: .seconds(5)
)
try await session.start()
try await session.discover()

let workspaces = await session.networkObjects()
    .filter { $0.objectType == GnosticObjectType.workspace }

let updates = await session.catalogUpdates()
for await change in updates {
    // Observe .advertised, .deadvertised, or .providerEvicted.
}

await session.stop()
```

The session and all its clients throw one error type, `GnosticClientError`. Its
`reasonCode` is stable, and its `errorDescription` explains the failure to a person.

`connectTimeout` bounds the wait for the transport to report online. A start that
fails at once, such as a refused connection or a rejected login, does not wait for
it. `start` tears the session down and throws an error that gives the cause:
`brokerUnreachable` for MQTT, `connectionFailed` for Zenoh. On macOS, a refused MQTT
connection takes up to 10 seconds and its cause is missing
([axoloty#1411](https://github.com/phynics/axoloty/issues/1411)). `discoverTimeout` bounds how
long `discover(timeout:)` collects resolve responses; a per-call timeout
overrides it. Empty credential strings are treated as absent, and a password
without a username is rejected before connecting.

A per-object deadvertisement removes only that provider's record and yields
`NetworkCatalogChange.deadvertised`. A lifecycle identity deadvertisement, or
the expiry of the provider's last record, removes every record owned by the
provider and yields only `NetworkCatalogChange.providerEvicted`. Both are reflected by
`networkObjects(includeIncompatible:)` and `object(id:providerID:)`.

### Observe raw wire events

`session.rawEvents()` returns a bounded, best-effort stream of
`GnosticRawWireEvent` values for the session's own connection. It covers
advertisements, deadvertisements, discover and query responses, call/return
traffic, and channel traffic, including channels whose identifiers the caller
does not know in advance.

```swift
let raw = await session.rawEvents()
for await event in raw {
    // event.kind, event.sourceId, event.correlationId,
    // event.objectType, event.targetObjectId, event.channelId, event.payload
}
```

The stream retains at most 64 pending events and drops the oldest when an
observer falls behind, so it never blocks the runtime. The signatures of
`GnosticRawWireEvent` are supported; only delivery is best effort. Events are
not persisted or replayed, so do not rely on seeing every event. Use the typed
clients for behavior.

## Run Turns from a consumer

`session.turnClient()` returns a `GnosticTurnClient` over the session's own
connection. It runs a Turn, replays it by client turn ID, streams its updates,
and answers permission requests.

```swift
let turns = try session.turnClient()
let result = try await turns.run(
    message: "Summarize the attached workspace.",
    timelineID: timelineID,
    clientTurnID: "summary-1"
)

// Re-read the same Turn without running it again.
let replay = try await turns.replay(
    timelineID: timelineID,
    clientTurnID: "summary-1"
)
```

Every call resolves the addressed Timeline from the catalog and requires its
operating Runtime instance to be advertised by the same provider; pass `providerID` to pin the serve
explicitly. A stable `clientTurnID` names the Turn so the serve deduplicates
retries and retains its updates: `replay` re-reads them, `updates` streams
them, and a retry of `run` with the same `clientTurnID` and message attaches to
or replays the existing Turn instead of starting a second one (a different
message fails with a conflict). Without a `clientTurnID`, `run` makes a new one
and the result names it. Supply your own when you want to cancel the Turn, to
subscribe to its updates first, or to retry or replay it after an error. A second call
without one is a new Turn, also when only the answer of the first was lost. Cancelling the surrounding Swift `Task` stops only the
local wait; call `turns.cancel(timelineID:clientTurnID:providerID:)` to send
an explicit `me.atkn.gnostic.turn.cancel` request to the owning Node. See
[Observe a Turn and reconnect](Documentation/Compatibility/0.5.0.md#observe-a-turn-and-reconnect).

## Attach Workspaces from a consumer

`session.workspaceClient()` returns a `GnosticWorkspaceClient` for the
Workspace lifecycle a consumer drives.

```swift
let workspaces = try session.workspaceClient()
try await workspaces.attach(
    workspaceID: workspaceID,
    to: timelineID
)

let status = await workspaces.effectiveStatus(workspaceID: workspaceID)

try await workspaces.detach(workspaceID: workspaceID, from: timelineID)
```

To attach is to consent: the Timeline's Runtime can then read everything in the
Workspace. Ask the user before you call `attach`. Attach and
detach address the Timeline's serving provider. A consumer cannot call the tools
of a Workspace. Only a Runtime can, through the gateway of its Node.
`attachmentStatus(workspaceID:)` reports the Node's durable attachment intent;
`effectiveStatus(workspaceID:)` reports whether that intent is usable now.

Both clients are valid only while the session runs. After `session.stop()` later
calls fail by transport timeout; create a new client from a new session.

## Create and rename Timelines from a consumer

`session.timelineClient()` returns a `GnosticTimelineClient` over the session's
own connection. It creates a Timeline under a discovered Runtime instance and renames a
discovered Timeline, using the existing `timeline.create` and `timeline.update`
serve handlers.

```swift
let timelines = try session.timelineClient()

let created = try await timelines.create(
    title: "Research",
    runtimeInstanceID: runtimeInstanceID
)

let renamed = try await timelines.update(
    timelineID: created.timelineID,
    title: "Research notes"
)
```

A Timeline starts in a scratch folder. To choose another one, pass
`project: .local(path)` to `create`. The path must lie inside a folder that the
operator allows; `projectRoots(runtimeInstanceID:)` lists these folders. See
[Choose a Project from a client](Documentation/Compatibility/0.5.0.md#choose-a-project-from-a-client) for the setting and the
refusals.

A Node with many Timelines advertises only its newest ones. `list(providerID:)`
returns all of them, and every client operation accepts their identifiers. A
Workspace on another Node accepts calls only for an advertised Timeline. See
[transport selection](Documentation/Compatibility/0.5.0.md#transport-selection) for the limits.

Every call resolves the serving provider from the catalog and requires the
operating Runtime instance to be advertised by it; discovery is refreshed only
when the target is absent. Pass `providerID` to `create` to pin the Runtime
instance's provider. The client reuses the session transport, so a consumer
never opens a second connection for the same broker identity. Timeline deletion
is not exposed because no delete operation exists in the Gnostic wire contract.

## Catalog target failures

Every typed client resolves its target through one policy. The catalog is
refreshed at most once per call, and only when the target is absent (for a
node-wide diagnostics call, when no provider advertises a Runtime instance). For an
absent Timeline, the client also asks the visible Nodes, because a Node with many
Timelines does not advertise all of them. After
that refresh the call fails with the error below. The operating Runtime instance
check reads the catalog as it stands and never refreshes it. A pinned `providerID` that does not
own the target is `providerMismatch` for every client. For a Timeline that is not
advertised, only the pinned Node is asked, so the error is `timelineUnavailable`.
The error is the same if the Node of such a Timeline is visible but does not answer.

A call can name a Node by its `nodeID` instead, and then also fail with
`nodeUnavailable` or `nodeAmbiguous`. When two providers of one Node advertise a
target, the client first asks each one. "Two providers" in this table then means
that not exactly one of them answers, or that they are of different Nodes. See
[Address a Node by its ID](Documentation/Compatibility/0.7.0.md#address-a-node-by-its-id).

| Client | Failure | Public error |
| --- | --- | --- |
| Turn | Timeline absent, or no single operating Runtime instance | `timelineUnavailable` |
| Turn | Timeline advertised by two providers, and none pinned | `timelineAmbiguous` |
| Turn | Pinned provider does not own the Timeline | `providerMismatch` |
| Turn | Operating Runtime instance not advertised by the Timeline's provider | `runtimeInstanceUnavailable` |
| Workspace attach, detach | Timeline absent, or advertised by two providers | `timelineUnavailable`, `timelineAmbiguous` |
| Workspace attach, detach | Pinned provider does not own the Timeline | `providerMismatch` |
| Timeline create | Runtime instance absent or ambiguous | `runtimeInstanceUnavailable`, `runtimeInstanceAmbiguous` |
| Timeline create | Pinned provider does not own the Runtime instance | `providerMismatch` |
| Timeline update | Timeline absent, or no single operating Runtime instance | `timelineUnavailable` |
| Timeline update | Timeline advertised by two providers | `timelineAmbiguous` |
| Timeline update | Operating Runtime instance not advertised by the Timeline's provider | `runtimeInstanceUnavailable` |
| Timeline list | No provider advertises a Runtime instance, or the pinned provider advertises none | `nodeUnavailable` |
| Timeline list | More than one provider advertises a Runtime instance, and none is pinned | `nodeAmbiguous` |
| Timeline list | The Node cannot return the complete list | `invalidResponse` |
| Timeline status | Timeline absent, or advertised by two providers | `timelineUnavailable`, `timelineAmbiguous` |
| Diagnostics node | No provider advertises a Runtime instance, or the pinned provider advertises none | `nodeUnavailable` |
| Diagnostics node | More than one provider advertises a Runtime instance | `nodeAmbiguous` |
| Diagnostics Runtime instance | Runtime instance absent, ambiguous, or pinned to another provider | `runtimeInstanceUnavailable`, `runtimeInstanceAmbiguous`, `providerMismatch` |
| Diagnostics timeline | Timeline absent, ambiguous, or pinned to another provider | `timelineUnavailable`, `timelineAmbiguous`, `providerMismatch` |
| Diagnostics timeline | Operating Runtime instance not advertised by the Timeline's provider, or none named | `runtimeInstanceUnavailable`, `timelineUnavailable` |

## Use ACP

`gnostic acp` is an opt-in ACP v2 preview for existing client applications.
The frontend maps an ACP Session to a Gnostic Timeline and mediates access to
the selected Runtime instance. The Runtime owns its conversation and model
execution. On the Node side, Runtime supervision uses ACP v2 over stdio.
The native Swift products `GnosticClient` and `GnosticProtocol` expose
Timeline operations and observation without requiring ACP schema types.

The [compatibility declaration](Documentation/Compatibility/0.5.0.md#package-and-protocol)
records the pinned preview, text-only prompts and tested peers.
See the [Runtime integration guide](Documentation/Extending/acp-runtime.md)
for configuring an independent ACP Runtime.

Start the client process with `gnostic acp --config <manifest>` for the
configured broker or router. New Sessions use scratch by default. To open a
repository at the same path on the Runtime's Node, add the repository
directory to that Runtime's `projectRoots` and start the frontend with
`gnostic acp --config <manifest> --use-client-cwd`. A refused folder fails
Session creation. See [ACP Project selection](Documentation/Compatibility/0.6.0.md#acp-project-selection).

For compatibility with
[pi-acp-client](https://github.com/phynics/pi-acp-client), you can emit
runtime-targeted profile descriptors (the `profiles` helper is deprecated
vocabulary under ADR 0020 O7 and kept for compatibility while clients target
Runtime instances):

```sh
gnostic acp profiles --json
```

Profiles select a Runtime instance with `--runtime`. When multiple Nodes
advertise the same instance, the generated profile adds `--node` or, when
a stable Node identity is unavailable, `--provider`.

Start `gnostic serve` with a writable `GNOSTIC_STATE_HOME` or an explicit
`--turn-log` path. Each Node needs its own state folder: the folder of the
`--turn-log` file if you use that option, otherwise `GNOSTIC_STATE_HOME`. A
second Node on the same folder stops at start. Restart with the same durable state and Node identity to
recover Timeline records. Runtime Session continuity still depends on the
Runtime and on confirmed resume. See the
[Timeline and Session contract](Documentation/Compatibility/0.5.0.md#timeline-and-session-behavior).

If a resume of a used Session fails, the Session is `ambiguous`. The owning Node
sends no prompt until a resume succeeds, and the next prompt sends it again. If
it never succeeds, an operator can
[abandon the Session and keep the Timeline](Documentation/Compatibility/0.6.0.md#recover-an-ambiguous-session)
after stopping the Node and acknowledging the loss of Runtime context.

## Extend Gnostic

- [Integrate an ACP Runtime](Documentation/Extending/acp-runtime.md)
- [Implement a Workspace adapter](Documentation/Extending/workspace-adapters.md)

## Develop and validate

For NixOS host tooling, a reusable Node image, and systemd deployment,
see [Test and deploy Gnostic on NixOS](Documentation/Deployment/NixOS.md).

Use the repository container for package development and validation:

```sh
make worktree-bootstrap
make verify
make docs-check
make harness-test
make container-smoke
```

`make verify` runs the host harness, documentation and public API checks,
and the Swift test suite. The harness uses fake container runtimes and covers
build locking, worktree isolation, smoke delegation, and T4 acceptance helpers.
Run it separately with `make harness-test`. On Linux, the host harness needs
Node.js and `flock`. `nix run .#verify` supplies both.

The smoke targets exercise the standalone runner, ACP clients, and container
setup.

### Reproduce a flaky subprocess test

Swift Testing repetitions (ST-0024) stress the subprocess and ACP suites without
changing the gate. Run them inside the container:

```sh
make shell
swift test --cache-path /workspace/.swiftpm-cache --disable-automatic-resolution \
  --build-system native -Xswiftc -warnings-as-errors \
  --filter GnosticCLITests.ACPSubprocessTests --repeat 20
```

`--repeat 20` bounds the run; `--repeat-until fail` stops at the first failure.
`make acp-smoke` remains the gate; repetitions only help reproduce an
intermittent failure.

### Soak the serve runtime

`make soak` runs `gnostic serve` with the deterministic ACP fixture agent and
drives scripted Turns for a configurable duration. It samples the serve
process's RSS, threads, file descriptors, authoritative journal bytes, and bounded
Turn-ledger sizes. The driver records each Turn's latency in milliseconds. The
run fails when a configured bound is exceeded, metrics are invalid, the driver
fails, metrics stop updating for more than three effective writer intervals,
or no Turns complete. The writer interval has a one-second minimum. It is separate from
`make verify`.

```sh
make soak
SOAK_DURATION_SECONDS=300 SOAK_MAX_RSS_KB=2097152 make soak
```

`SOAK_MAX_RSS_KB`, `SOAK_MAX_THREADS`, `SOAK_DURATION_SECONDS`,
`SOAK_TURNS`, `SOAK_TURN_INTERVAL_MS`, and `SOAK_PROMPT_BYTES` tune the run. These settings are
forwarded into the pinned container. Each run retains its logs, raw samples,
state, dependency lockfile, source revision, and exit status under a unique
`.testing/soak/run-*` directory. `SOAK_ARTIFACT_ROOT` selects a different parent
inside the mounted worktree. `SOAK_PROMPT_BYTES` fills each prompt up to that
size, at most 65,536 bytes; the default sends a short prompt. The TSV columns are timestamp, RSS KB, threads,
in-flight Turns, retained Timelines, retained identities, retained completions,
tombstones, completed bytes, identity capacity, completion capacity, file
descriptors, and journal bytes. Build logs and failing runs are retained too.

An eight-hour candidate run requires `CONTAINER_TIMEOUT` above 28,800 seconds.
This example submits a finite identified workload and observes resources for eight
hours:

```sh
CONTAINER_TIMEOUT=30000 SOAK_DURATION_SECONDS=28800 SOAK_TURNS=512 make soak
```
 Choose a Turn count below the configured identity capacity; exceeding it
is an expected admission failure, not a successful soak. This command alone
does not satisfy owner manual acceptance or external-peer conformance. The
[T4 owner acceptance runbook](Documentation/Acceptance/T4-owner-acceptance.md)
covers the manual drills.

The retained ledger metrics describe Gnostic admission state. Runtime memory
and model context remain Runtime-owned.

### Generate an SBOM

`make sbom` writes SPDX 3.0.1 and CycloneDX 1.7 SBOMs for the SwiftPM
dependency graph to `.testing/sbom/`. Use it to attach supply-chain metadata to
a release; it is not part of `make verify`. The output embeds a random serial
number and a creation timestamp, so it is not byte-deterministic, and SwiftPM
warns that it omits build-time conditionals. It also does not cover the
container's system packages, such as mosquitto and Node.js.

## Use the host container wrapper

The Linux `gnostic` binary that `make build` produces runs inside the
development container. Host tools that cannot run the Linux binary directly,
such as [`pi-acp-client`](https://github.com/phynics/pi-acp-client), call
`Scripts/gnostic-container.sh` as `gnostic`.

Install it on `PATH`:

```sh
ln -s "$PWD/Scripts/gnostic-container.sh" ~/.local/bin/gnostic
```

The wrapper resolves the per-worktree build directory that `make build` uses
(keyed by canonical worktree path via `Scripts/gnostic-build-path.sh`). Set
`GNOSTIC_BUILD_ROOT` to override the build root, `GNOSTIC_IMAGE` to select the
image, and `CONTAINER_RUNTIME` to select `podman` or `docker`.

Run `gnostic --wrapper-info` to print the wrapper path, the repository root,
the build root, the binary path, the build revision, and the checkout
revision. The wrapper warns on standard error when the build revision differs
from the checkout revision, which means the build cache holds a binary from
another branch.

The wrapper forwards the `GNOSTIC_*` variables the CLI reads: `GNOSTIC_CONFIG`,
`GNOSTIC_HOST`, `GNOSTIC_PORT`, `GNOSTIC_NAMESPACE`, `GNOSTIC_STATE_HOME`,
`GNOSTIC_TRANSPORT`, and `GNOSTIC_MQTT_*`. The container sees `~/.gnostic` at
`/root/.gnostic` and `~/.local/state/gnostic` at `/root/.local/state/gnostic`.
`GNOSTIC_CONFIG` and `GNOSTIC_STATE_HOME` must name paths under those host
directories; the wrapper rejects any other path with a diagnostic instead of
silently dropping it.

## Choose a Timeline Project

Set a Timeline's Project independently from its attached Workspaces. A local
Project makes the Runtime session start in the selected repository directory;
a scratch Project gets a new owner-only temporary directory for its Session.

```sh
gnostic config timeline add "Repository" --project-local /work/repository
gnostic config timeline update <timeline-id> --project-scratch
```

You can also set `project` in the Timeline manifest to
`{"kind":"local","path":"/work/repository"}` or `{"kind":"scratch"}`.
Changing the Project `cwd` opens a new ACP Session on the same Timeline. Gnostic
reports no guarantee that the new Session retained prior model reasoning.
Neither placement is a filesystem sandbox: the Runtime can access paths
permitted to its operating-system user. Workspace tools remain MCP-gateway
mediated regardless of Project placement.

## Run the local ACP stack

For manual testing, start a Node as described in [Start a Node](#start-a-node)
and discover a profile as described in [Use ACP](#use-acp). Set
`GNOSTIC_STATE_HOME` to a writable directory that survives Node restart. An
isolated test namespace separates discovery and routing from other deployments.

## Smoke-test the Node

Run `make runner-smoke` to start `gnostic serve` with a fixture ACP Runtime,
complete a Turn, and check that the Runtime process exits with the Node. The
development container supplies a local Mosquitto broker. The test needs no
provider or broker credentials.

To start a development Node yourself, use a Node manifest and a writable state
directory:

```sh
GNOSTIC_STATE_HOME="$HOME/.local/state/gnostic" gnostic serve --config ./node.json
```
