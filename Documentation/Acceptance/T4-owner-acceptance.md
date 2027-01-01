# Run the T4 owner acceptance drills

This runbook runs the five T4 drills from
[#552](https://github.com/phynics/Gnostic/issues/552), for 0.6.0
([#930](https://github.com/phynics/Gnostic/issues/930)), against a release build of
Gnostic, on macOS and Linux. You start two Nodes on one broker, drive them with an
ACP client, and read the Timeline journal on disk.

The fixtures that the commands use are in
[`Tests/Fixtures/T4Acceptance`](../../Tests/Fixtures/T4Acceptance/README.md).
That page lists every option. The contract that the drills check is in the
[0.5.0](../Compatibility/0.5.0.md) and [0.6.0](../Compatibility/0.6.0.md)
compatibility pages.

## What was proven where

The outputs below come from Zenoh runs of release builds. The latest run used
`0.6.0` (commit `b05445b8` of [#1051](https://github.com/phynics/Gnostic/pull/1051))
with Axoloty 1.10.0, on Zenoh with router 1.10.2 and again on MQTT. It ran on Linux on
2027-01-01 in the development container (x86_64, 4 cores, Podman 6.2.1, Swift 6.4.0).
Every drill had the documented outcome on both transports, and no prompt was sent
twice.

**How the Linux run was made.** The release binaries were built first. A script then
took the `sh` code blocks from [Prepare the shell](#prepare-the-shell) to the end of
Drill 5 and ran them in order in one container shell, opened with
`container-shell.sh`. Each transport had its own container. The expected outputs were
corrected from these runs. [Drill 1 with an external Runtime and a real model](#repeat-drill-1-with-an-external-runtime)
did not run on Linux for `0.6.0`. Its last Linux run, on 2026-12-31, used Zenoh
and `main` at `fbb273f` (`0.6.0-dev`).

**How the macOS run was made.** The same commit ran on a Mac (Apple M1, macOS 27.0.1,
Swift 6.4.4) on 2027-01-01. A two-Node Turn ran on MQTT and on Zenoh with the
documented outcome. `make macos-product-proof` ran 1,182 tests: 1,177 passed and 5 were
skipped. The target still ended with an error, because two of the skipped tests need a
Zenoh router and were not on its list of expected skips. The list has them now. On
macOS, a refused MQTT connection is still reported only after 10 seconds and without
its cause ([axoloty#1411](https://github.com/phynics/axoloty/issues/1411)). Drills 1
and 5 last ran on macOS with `0.6.0-rc.5`. Drill 1 with Codex ACP and a real model
last ran there with `0.6.0-rc.4`. Drills 3 and 4 last ran there on 2026-12-31, with
`0.6.0-rc.2`.

These parts did not run:

- Drill 2 on macOS;
- the by-hand `gnostic-workspace-attach` command, which has placeholders (the
  `--on-session` hook runs the same command in every drill).

The Linux script fed each block to the shell from a file, with standard input closed,
and did not type it. Run IDs, process IDs, and times differ on each run, and so
does `elapsedSeconds` by a second or two. Journal sequence numbers in the Drill 4
steps 5 and 6 depend on the commands before them, so they match only if you ran
the drills in this order.

| Part | Linux, dev container | macOS |
| --- | --- | --- |
| Release build of `gnostic`, `gnostic-workspace-attach` | Run | Run |
| Broker, two Nodes, Workspace attach | Run | Run on MQTT |
| Drill 1 with the fixture Runtime | Run | Run on MQTT |
| Drill 1 with an external Runtime and a real model | Run on `fbb273f` with Codex ACP and DeepSeek V4.1 Flash | Run on MQTT with the same Runtime and model |
| Drill 2 | Run | Not run on current code |
| Drills 3 and 4 | Run | Run on MQTT with `0.6.0-rc.2` |
| Drill 5 | Run | Run on MQTT |
| Drill 4 with a Workspace call in flight, and with only the broker stopped | Run | Run on MQTT with `0.6.0-rc.2` |

One gap is open. When a Workspace Node dies during a call, the client and the
journal cannot tell this from a Runtime failure (finding 7,
[#740](https://github.com/phynics/Gnostic/issues/740)).

The outputs in this runbook come from Linux. On macOS, paths and times differ.

## Before you start

You need these tools. The Linux column lists what the development container
already provides.

| Tool | Linux | macOS |
| --- | --- | --- |
| Swift 6.4.0 toolchain | In the container image `swift:6.4.0-noble` | Swift 6.4 from Xcode or swift.org. The run used 6.4.4. `Package.swift` declares `swift-tools-version: 6.4` and macOS 26. |
| Container runtime | `podman` or `docker`, for `container-shell.sh` | Not needed |
| Node.js 22 | In the container (22.18.0) | `brew install node@22`. The run used 24.22.3. |
| Zenoh C library and `zenohd` 1.10.2 | In the container | Install both from the Zenoh releases, so that `pkg-config --modversion zenohc` prints `1.10.2` before you build. Not run on current code. Without them, use `--transport mqtt`. |
| Mosquitto broker, only for an MQTT run | In the container | `brew install mosquitto`. The run used 2.1.4. |
| Git | From your distribution | Xcode command line tools |

Run `swift --version` and confirm that it prints `Swift version 6.4`. In the
container it prints `Swift version 6.4 (swift-6.4-RELEASE)`.

## Build the release binaries

You need two executables: `gnostic` and `gnostic-workspace-attach`. A release build took about 10 minutes on an idle
4-core machine with a warm package cache. Expect about 30 minutes from a cold
cache on a loaded machine.

On Linux, build inside the container. `make shell` does not give you a shell:
the container runner starts the container without stdin, so `bash` exits at once.
[`container-shell.sh`](../../Tests/Fixtures/T4Acceptance/container-shell.sh) starts
the same image with the same mounts and the same host user, and it keeps the
terminal. Run it from the repository root. Without arguments it opens a shell.
With arguments it runs one command and exits. It stops the container after
`CONTAINER_TIMEOUT` seconds, 7200 by default.

The script takes the build directory lock only when you give it a command, as the
Make targets do. The command waits up to `BUILD_LOCK_TIMEOUT` seconds, 1800 by
default, so a `make clean` or `make build` in the same worktree cannot remove
artifacts during the build, and the build cannot start during theirs. A shell
takes no lock: it stays open for hours, and a lock would block every Make target
in the worktree for as long. The shell mounts the build directory read-only,
because the drills only run the built binaries. While a shell is open, do not run
`make clean` or a build for the same worktree and configuration.
[`selftest.sh`](../../Tests/Fixtures/T4Acceptance/selftest.sh) checks the locking
with a fake runtime.

1. Resolve the dependencies:

   ```sh
   make resolve
   ```

2. Build the two products in the container. The first run builds every
   dependency:

   ```sh
   Tests/Fixtures/T4Acceptance/container-shell.sh bash -c '
       FLAGS="--cache-path /workspace/.swiftpm-cache --disable-automatic-resolution --build-system native -c release"
       swift build $FLAGS --product gnostic &&
       swift build $FLAGS --product gnostic-workspace-attach &&
       swift build $FLAGS --show-bin-path'
   ```

   The last command prints the directory that holds the binaries. Keep it. On
   Linux x86_64 it is `/workspace/.build/x86_64-unknown-linux-gnu/release`. SwiftPM
   prints a deprecation warning for `--build-system native`. The repository pins it
   on purpose.

On macOS, build natively from the repository root. Without `--build-system native`,
SwiftPM puts the binaries in a different directory:

```sh
swift build --build-system native -c release --product gnostic
swift build --build-system native -c release --product gnostic-workspace-attach
swift build --build-system native -c release --show-bin-path
```

## Prepare the shell

Run the rest of this runbook in one shell. On Linux, open a new container shell
with `Tests/Fixtures/T4Acceptance/container-shell.sh`. Every Node and the broker
run in the background of that shell, and the helpers write their logs under
`$T4_WORK/logs`. The shell mounts the release build directory read-only, so you
cannot rebuild in it. The container is removed when you leave the shell, so copy
any output you want to keep out of `$T4_WORK` first. The container has no `git`
metadata for a worktree, so run `git rev-parse HEAD` on the host.

1. Set the paths. `REPO` is the repository root and `T4_BIN` is the directory
   that `swift build --show-bin-path` printed. The values below are for Linux x86_64
   in the container. On macOS, use `REPO=$(git rev-parse --show-toplevel)` and
   `T4_BIN=$REPO/.build/release`. Homebrew installs `mosquitto` in a folder that is
   often not on `PATH`, so also run `export PATH="$(brew --prefix)/sbin:$PATH"`:

   ```sh
   export REPO=/workspace
   export T4_BIN=/workspace/.build/x86_64-unknown-linux-gnu/release
   export T4_WORK=$(mktemp -d)
   export T4_FIXTURES=$REPO/Tests/Fixtures/T4Acceptance
   ```

2. Confirm the version:

   ```sh
   "$T4_BIN/gnostic" --version
   ```

   Expected output:

   ```text
   0.6.0
   ```

3. Install the fixture dependencies. Both packages pin `@agentclientprotocol/sdk`
   `2.0.0`:

   ```sh
   npm ci --prefix "$REPO/Tests/Fixtures/ACPAgent"
   npm ci --prefix "$T4_FIXTURES"
   ```

4. Render the manifests and load the helpers. If another process already listens
   on port 7447 (a macOS host, for example; the Linux container has its own
   network), add `--broker-port 7448`. To run the acceptance on MQTT, add
   `--transport mqtt`; the usual port is then 1883:

   ```sh
   eval "$(node "$T4_FIXTURES/render.mjs" --work "$T4_WORK" --repo "$REPO" --print-env)"
   . "$T4_FIXTURES/t4.sh"
   ```

   `render.mjs` generates fresh UUIDs and a namespace such as `t4-4843e2a0`,
   so the run cannot meet a stale Node on a shared broker. It writes the files
   described in [Manifests and startup order](#manifests-and-startup-order) and
   exports `T4_NODE_A_ID`, `T4_NODE_B_ID`, `T4_RUNTIME_ID`, `T4_WORKSPACE_ID`,
   `T4_NAMESPACE`, the transport, and the broker address. In this runbook, "broker"
   means the Zenoh router, or Mosquitto in an MQTT run.

5. Check both manifests before you start anything:

   ```sh
   "$T4_BIN/gnostic" config validate --config "$T4_WORK/node-a.json"
   "$T4_BIN/gnostic" config validate --config "$T4_WORK/node-b.json"
   "$T4_BIN/gnostic" doctor --config "$T4_WORK/node-b.json"
   ```

   Expected output:

   ```text
   Configuration is valid.
   Configuration is valid.
   [ok] manifest: Configuration is valid. (<T4_WORK>/node-b.json)
   [ok] workspace: Workspace 'T4 files' path exists. (<T4_WORK>/workspace-root)
   Healthy: 0 error(s), 0 warning(s).
   ```

## Manifests and startup order

`render.mjs` fills two templates:
[`node-a.template.json`](../../Tests/Fixtures/T4Acceptance/manifests/node-a.template.json)
and
[`node-b.template.json`](../../Tests/Fixtures/T4Acceptance/manifests/node-b.template.json).
Open the rendered files in `$T4_WORK` when you want to see or change a value.

**Node B** (`node-b.json`) hosts one Workspace. The template holds this entry:

```json
{
	"id": "<T4_WORKSPACE_ID>",
	"kind": "filesystem",
	"name": "T4 files",
	"uri": "<T4_WORK>/workspace-root"
}
```

Node B serves two files from that root: `note.txt` (40 bytes) and `large.txt`
(6,200 bytes). Its tools are `list_directory` and `read_file`.

**Node A** (`node-a.json`) hosts one Runtime instance and its default Timeline.
The Runtime launch fields are the only part that changes between Runtimes:

| Runtime | `command` | `args` | `env` keys |
| --- | --- | --- | --- |
| Fixture (default) | `node` | `["<REPO>/Tests/Fixtures/ACPAgent/agent.mjs"]` | `GNOSTIC_ACP_FIXTURE_*` |

The fixture Runtime is deterministic and needs no provider. It answers a prompt
with `reply: <prompt>`, reads a Workspace file when the prompt contains
`[fixture:workspace-tool]`, and holds a Turn open for 20 seconds when the prompt
contains `[fixture:wait]`.

`render.mjs` also writes four variants of `node-a.json`.
They differ only in the Runtime's environment: `node-a.permission-approve.json`,
`node-a.permission-deny.json`, `node-a.permission-unanswered.json`, and
`node-a.large.json`.

Start the processes in this order. Node B comes first so that its Workspace is
advertised before you attach it. Wait for each `online` line.

```sh
t4_broker_start
t4_node_start b "$T4_WORK/node-b.json" "$T4_WORK/state-b"
t4_node_start a "$T4_WORK/node-a.json" "$T4_WORK/state-a"
```

Expected output:

```text
zenoh broker online at 127.0.0.1:7447 (pid <pid>)
node b online (pid <pid>)
node a online (pid <pid>)
```

Confirm that both Nodes are visible on the broker:

```sh
"$T4_BIN/gnostic" inspect list --config "$T4_WORK/node-a.json"
```

Expected output, one object per line, in any order. Run it a second time if a
line is missing, because discovery takes a moment:

```text
me.atkn.gnostic.RuntimeInstance  <runtime-id>  <node-a-provider>  gnostic-deterministic-acp-fixture
me.atkn.gnostic.Workspace  <workspace-id>  <node-b-provider>  <T4_WORK>/workspace-root  available uri=<T4_WORK>/workspace-root tools=[list_directory,read_file]
me.atkn.gnostic.Timeline  <timeline-id>  <node-a-provider>  T4 default Timeline
```

`t4_node_start` waits for the log line `advertised objects`, which `gnostic serve`
writes after it connects to the broker. That line is the reliable sign that a Node
is up. `gnostic serve` writes its `gnostic serve online` line to standard output
without flushing, so with output in a file the line appears only when the Node
exits (finding 4).

## Attach the Workspace to a Timeline

`gnostic` has no command that attaches a Workspace to a running Timeline. Two
mechanisms exist, and only one fits this journey.

- **The `attachments` manifest field.** Set `scope` to `network` and `uri` to the
  Workspace's advertised `uri`. `gnostic config timeline attach-workspace
  <timeline-id> <workspace-id> --network <uri>` writes it. Node A then advertises
  the Workspace in the Timeline's `attachedWorkspaceIDs`, and the Workspace
  resolves lazily. This works only for a Timeline that is listed in the
  manifest. `gnostic acp` does not use such a Timeline. Each `session/new`
  creates a new Timeline that no manifest lists. An earlier proof run showed that Node A
  advertises the attachment. It did not exercise a tool call through it, and
  the runs on `7e2947f` did not exercise this path either.
- **A client call.** The `workspace.attach` operation attaches a discovered
  Workspace to any Timeline, including one that `session/new` just created. No
  `gnostic` command makes this call, so this change adds the executable
  `gnostic-workspace-attach`. It is a short consumer of the public
  `GnosticClient` API (85 lines) that makes the same call as the two-Node
  integration test. It compiles unchanged against the `GnosticClient` API of
  `7e2947f`.

`client.mjs --on-session "$T4_ATTACH_CMD"` runs the attach right after
`session/new`. The client exports the new Timeline ID as
`T4_SESSION_TIMELINE_ID`, and `$T4_ATTACH_CMD` expands to:

```sh
gnostic-workspace-attach --transport zenoh --host 127.0.0.1 --port 7447 --namespace <T4_NAMESPACE> --workspace <T4_WORKSPACE_ID> --timeline "$T4_SESSION_TIMELINE_ID"
```

To attach by hand, run that command with a Timeline ID. Expected output:

```text
attached workspace <workspace-id> to timeline <timeline-id> (effective status: available)
```

You can attach at any time. A Workspace attached during a Turn takes effect on the
next Turn. How the Runtime learns about the new tools depends on the Runtime; see
[Workspace tools that change during a session](../Compatibility/0.5.0.md#workspace-tools-that-change-during-a-session).

## Drill 1: Run the two-Node operator journey

This drill checks that a client Turn on Node A reaches a Workspace on Node B and
that Node A keeps the authoritative Timeline journal.

1. Run one Turn. The client creates a session, attaches the Workspace, sends the
   prompt, and closes the session:

   ```sh
   t4_client --on-session "$T4_ATTACH_CMD" \
       --prompt 'read the remote file [fixture:workspace-tool]' \
       --client-turn-id journey-1 --state-file "$T4_WORK/session.json"
   ```

   Expected output:

   ```text
   initialize: protocolVersion=2
   session/new: sessionId=<session-id> timeline=<timeline-id>
   attached workspace <workspace-id> to timeline <timeline-id> (effective status: available)
   on-session: exit 0
   session/prompt 1: "read the remote file [fixture:workspace-tool]" clientTurnID=journey-1
   update user_message: "read the remote file [fixture:workspace-tool]"
   update state_update: state=running
   update agent_message_chunk: "fixture "
   update agent_message_chunk: "reply: read the remote file [fixture:workspace-tool] | T4 note: the remote Workspace answered.\\n"
   update tool_call_update: Inspect fixture input status=pending
   update tool_call_update: Inspect fixture input status=completed
   update state_update: state=idle stopReason=end_turn
   session/prompt 1: accepted messageId=acp:user:journey-1
   session/close: ok
   summary: permissionRequests=0 failed=false elapsedSeconds=8
   ```

   The text `T4 note: the remote Workspace answered.` is the content of `note.txt`
   on Node B. The Runtime on Node A read it through the Gnostic MCP gateway. Gnostic asks
   no question before the read
   ([permission model](../Compatibility/0.6.0.md#permission-model)).

2. Read the Timeline journal on Node A:

   ```sh
   TIMELINE=$(t4_session_timeline "$T4_WORK/session.json")
   ls -l "$(t4_journal "$TIMELINE")"
   t4_journal_summary "$TIMELINE"
   ```

   Expected output:

   ```text
   -rw------- 1 <user> <group> 8182 <date> <T4_WORK>/state-a/timeline-journals/<node-a-id>/timeline-<timeline-id>-v1.jsonl
     1 seq=1 replayEpochStarted
     2 seq=2 timelineCreated
     3 seq=3 sessionTransition live
     4 seq=4 workspaceAttached network
     5 seq=5 turnAdmitted
     6 seq=6 sessionTransition live
     7 seq=7 acpUpdate user_message
     8 seq=8 acpUpdate state_update
     9 seq=9 acpUpdate agent_message_chunk
    10 seq=10 acpUpdate agent_message_chunk
    11 seq=11 acpUpdate tool_call_update
    12 seq=12 acpUpdate tool_call_update
    13 seq=13 acpUpdate state_update
    14 seq=14 turnCompleted completed
   ```

   Check these facts. The journal file has mode `0600`. The sequence numbers are
   contiguous. `turnAdmitted` comes before every update. `workspaceAttached` has
   the scope `network`. `turnCompleted` has the outcome `completed`. The
   file size and timestamps differ on your machine.

   An `acpUpdate` record stores the Runtime's `session/update` frame as the exact
   JSON text that the Runtime sent, in a string field. `t4_journal_summary` parses
   that text to print the update kind. Open the file to see it.

3. Check that Node B holds no journal:

   ```sh
   ls "$T4_WORK/state-b"
   ```

   Expected output: nothing. The Timeline lives on Node A, and Node B only
   serves the Workspace.

4. Check that Node A stays responsive with more live sessions than the machine has
   cores. Each session holds its own Timeline, its own Workspace gateway, and its
   own Runtime process. An earlier build stalled here on a machine with 4 or fewer
   cores: the first Turn never reached the Runtime, and `workspace.attach` timed
   out (finding 1, now resolved). Open six more sessions, attach the Workspace to
   each, and read the file through each:

   ```sh
   for count in 1 2 3 4 5 6; do
       t4_client --on-session "$T4_ATTACH_CMD" --prompt "read the remote file [fixture:workspace-tool]" \
           --state-file "$T4_WORK/many-$count.json" --no-close | grep -E "FAILED|TIMED OUT|summary|T4 note" | cut -c1-120
   done
   "$T4_BIN/gnostic" inspect list --config "$T4_WORK/node-a.json" | grep -c 'me.atkn.gnostic.Timeline'
   ```

   Expected output, repeated six times and then the Timeline count:

   ```text
   update agent_message_chunk: "reply: read the remote file [fixture:workspace-tool] | T4 note: the remote Workspace answer
   summary: permissionRequests=0 failed=false elapsedSeconds=7
   ...
   8
   ```

   The count is the default Timeline, the one from step 1, and six new ones. On the
   4-core proof machine, all six Turns passed with seven live sessions, which is
   more than the two that stalled the earlier build. The proof machine ran the
   `fixture` Runtime for these sessions.

## Drill 2: Answer, refuse, and ignore a permission request

This drill checks the three outcomes of a Runtime permission request. The fixture
Runtime sends `session/request_permission`, and the matching manifest variant
tells it which outcome it must receive. If the Runtime receives a different
outcome, it fails the Turn.

The loop stops the Node A from Drill 1 first. Node B can keep running, because
these variants do not use the Workspace. The loop restarts Node A once per
variant. The third variant waits for the 120-second bound on an unanswered
request, so allow about two and a half minutes for it.

```sh
t4_node_stop a
for variant in approve deny unanswered; do
	t4_node_start a "$T4_WORK/node-a.permission-$variant.json" "$T4_WORK/state-a"
	case $variant in approve) answer=approve ;; deny) answer=deny ;; unanswered) answer=ignore ;; esac
	rm -f "$T4_WORK/fixture/permission.log"
	t4_client --permission $answer --timeout-ms 200000 --elapsed \
		--state-file "$T4_WORK/session-$variant.json" --prompt 'permission drill'
	echo "Runtime received: $(cat "$T4_WORK/fixture/permission.log")"
	t4_journal_summary "$(t4_session_timeline "$T4_WORK/session-$variant.json")" | grep -E "permissionDecision|turnCompleted"
	t4_node_stop a
done
```

Expected output for `approve`:

```text
[+  5s] initialize: protocolVersion=2
[+  5s] session/new: sessionId=<session-id> timeline=<timeline-id>
[+  5s] session/prompt 1: "permission drill"
[+  5s] update user_message: "permission drill"
[+  5s] update state_update: state=running
[+  5s] permission request 1: "Inspect fixture input" options=allow_once,reject_once
[+  5s] permission request 1: answered allow_once
[+  5s] update agent_message_chunk: "fixture "
[+  5s] update agent_message_chunk: "reply: permission drill"
[+  5s] update tool_call_update: Inspect fixture input status=pending
[+  5s] update tool_call_update: Inspect fixture input status=completed
[+  5s] update state_update: state=idle stopReason=end_turn
[+  5s] session/prompt 1: accepted messageId=<message-id>
[+  5s] session/close: ok
[+  5s] summary: permissionRequests=1 failed=false elapsedSeconds=5
Runtime received: {"optionId":"allow-once","outcome":"selected"}
  8 seq=8 permissionDecision approved
 14 seq=14 turnCompleted completed
```

Expected output for `deny`. The lines that match `approve` are left out:

```text
...
[+  5s] permission request 1: "Inspect fixture input" options=allow_once,reject_once
[+  5s] permission request 1: answered reject_once
...
[+  5s] update state_update: state=idle stopReason=end_turn
...
[+  5s] summary: permissionRequests=1 failed=false elapsedSeconds=5
Runtime received: {"optionId":"reject-once","outcome":"selected"}
  8 seq=8 permissionDecision denied
 14 seq=14 turnCompleted completed
```

Expected output for `unanswered`. The client never answers. After 120 seconds
Node A stops waiting. The lines that match `approve` are left out:

```text
...
[+  5s] permission request 1: "Inspect fixture input" options=allow_once,reject_once
[+  5s] permission request 1: not answering (waiting from t=5s)
[+125s] update agent_message_chunk: "fixture "
[+125s] update agent_message_chunk: "reply: permission drill"
...
[+125s] update state_update: state=idle stopReason=end_turn
...
[+125s] summary: permissionRequests=1 failed=false elapsedSeconds=125
Runtime received: {"outcome":"cancelled"}
  8 seq=8 permissionDecision unavailable
 14 seq=14 turnCompleted completed
```

Check these facts for `unanswered`. The Runtime received the ACP v2 outcome
`cancelled` and not a refusal such as `reject-once`. The journal records
`unavailable`, not `denied`. The Turn ended `completed` with `end_turn`, so the
unanswered request did not fail the Turn.

A client that answers `cancelled` at once (`--permission cancel`) gets the same
Runtime outcome and the same `unavailable` journal record without the wait.

## Drill 3: Restart Node A and resume the session

This drill checks that a restarted Node A recovers the Timeline from its journal
and that the client resumes the same session. It runs once after a clean stop and
once after an abrupt kill.

The Runtime keeps three logs in `$T4_WORK/fixture`. Clear them so that this drill
starts from empty logs. Node A is stopped at this point:

```sh
rm -f "$T4_WORK/fixture/starts.log" "$T4_WORK/fixture/resumes.log" "$T4_WORK/fixture/prompts.log"
t4_node_start a "$T4_WORK/node-a.json" "$T4_WORK/state-a"
t4_client --prompt 'first turn before the restart' --client-turn-id restart-1 \
	--state-file "$T4_WORK/session.json" --no-close
TIMELINE=$(t4_session_timeline "$T4_WORK/session.json")
t4_node_stop a
t4_node_start a "$T4_WORK/node-a.json" "$T4_WORK/state-a"
t4_client --resume "$T4_WORK/session.json" --prompt 'second turn after the restart' \
	--client-turn-id restart-2 --no-close
t4_journal_summary "$TIMELINE"
```

Expected output of the second client:

```text
initialize: protocolVersion=2
session/resume: sessionId=<session-id> timeline=<timeline-id>
session/prompt 1: "second turn after the restart" clientTurnID=restart-2
update user_message: "second turn after the restart"
update state_update: state=running
update agent_message_chunk: "fixture "
update agent_message_chunk: "reply: second turn after the restart"
update tool_call_update: Inspect fixture input status=pending
update tool_call_update: Inspect fixture input status=completed
update state_update: state=idle stopReason=end_turn
session/prompt 1: accepted messageId=acp:user:restart-2
summary: permissionRequests=0 failed=false elapsedSeconds=5
```

The session ID and the Timeline ID are the same as in the first client. Expected
journal summary:

```text
  1 seq=1 replayEpochStarted
  2 seq=2 timelineCreated
  3 seq=3 sessionTransition live
  4 seq=4 turnAdmitted
  5 seq=5 sessionTransition live
  ...
 13 seq=13 turnCompleted completed
 14 seq=14 replayEpochStarted
 15 seq=15 sessionTransition live
 16 seq=16 turnAdmitted
 17 seq=17 acpUpdate user_message
 ...
 24 seq=24 turnCompleted completed
```

Check these facts. The first record after the restart is a new
`replayEpochStarted`, so Node A reopened the same journal and kept the sequence
contiguous. `session/resume` resumed the Runtime Session, so the session is `live`
before the Turn is admitted. Nothing was lost or rewritten. Check the
Runtime side as well:

```sh
cat "$T4_WORK/fixture/starts.log"
cut -c1-90 "$T4_WORK/fixture/resumes.log"
```

Expected output: two `started` lines, because Node A started the Runtime twice,
and one `session/resume` request for the same Runtime session:

```text
started
started
{"sessionId":"fixture-session-<uuid>","cwd":"/tmp/gnostic-sc
```

Retry the first Turn by its ID. Node A returns the recorded Turn and does not send
a second prompt:

```sh
t4_client --resume "$T4_WORK/session.json" --prompt 'first turn before the restart' \
	--client-turn-id restart-1 --no-close
cat "$T4_WORK/fixture/prompts.log"
```

Expected output of the client: the recorded Turn, replayed. It starts with
`update user_message`, has no `running` update, ends with
`update state_update: state=idle stopReason=end_turn`, and reports
`failed=false`. Expected output of `prompts.log`: two lines, one per prompt the
Runtime ever received (`restart-1` and `restart-2`). The retry added none.

Now repeat the recovery after an abrupt loss. Kill Node A, restart it, and resume:

```sh
t4_node_kill a
t4_node_start a "$T4_WORK/node-a.json" "$T4_WORK/state-a"
t4_client --resume "$T4_WORK/session.json" --prompt 'turn after the SIGKILL' \
	--client-turn-id restart-3 --no-close
t4_journal_summary "$TIMELINE" | tail -12
grep -ciE "quarantin|corrupt|torn" "$T4_WORK/logs/a.log"
```

This drill sends no Workspace Turn after the restart. The automated two-Node tests
check that a resumed session keeps its Workspace tools (finding 6).

Expected output: the client reports `failed=false`. The journal ends with another
`replayEpochStarted` (`seq=25`), `sessionTransition live`, `turnAdmitted`, the
updates, and `turnCompleted completed` (`seq=35`).
The `grep` prints `0` and exits with status 1, as `grep -c` does when nothing
matches. Your shell may also print a `Killed` line for the Node A job. The kill came between Turns, so the journal had no torn
tail. A torn tail is truncated on open, and a corrupt committed prefix would
quarantine the Timeline as read-only. Either would appear in the Node A log.

## Drill 4: Kill a Node during a Turn

This drill checks what the client sees when a Node disappears in the middle of a
Turn, and that Gnostic never runs an admitted Turn twice.

1. Start both Nodes, attach the Workspace, and open a session:

   ```sh
   t4_node_stop a; t4_node_stop b
   rm -f "$T4_WORK/fixture/starts.log" "$T4_WORK/fixture/resumes.log" "$T4_WORK/fixture/prompts.log"
   t4_node_start b "$T4_WORK/node-b.json" "$T4_WORK/state-b"
   t4_node_start a "$T4_WORK/node-a.json" "$T4_WORK/state-a"
   t4_client --on-session "$T4_ATTACH_CMD" --prompt 'warm up' \
       --state-file "$T4_WORK/session.json" --no-close | tail -3
   TIMELINE=$(t4_session_timeline "$T4_WORK/session.json")
   ```

2. Send a Turn that stays open for 20 seconds, and kill Node A as soon as the
   Runtime has received the prompt. The Runtime appends one line to
   `prompts.log` for each prompt it receives, so a new line marks a Turn that is
   in flight:

   ```sh
   BEFORE=$(wc -l < "$T4_WORK/fixture/prompts.log" | tr -d ' ')
   t4_client --resume "$T4_WORK/session.json" --prompt 'long turn [fixture:wait]' \
       --client-turn-id kill-1 --timeout-ms 400000 --elapsed --no-close \
       > "$T4_WORK/kill-client.log" 2>&1 &
   CLIENT=$!
   t4_wait_prompts "$BEFORE" 30 && t4_node_kill a
   ```

   `t4_wait_prompts` fails with a message when the Runtime has not received the
   prompt within 30 seconds, and Node A is not killed then.

   `t4_node_kill a` sends `SIGKILL` to the `gnostic serve` process. The same
   command works on macOS and Linux, and the process gets no chance to shut down.
   To kill from another terminal, export the same `T4_WORK` there, source
   `t4.sh`, and run `t4_node_kill a`. Do not use `kill "$(cat "$T4_WORK/pids/a")"`
   or `pkill -f`: the system reuses a process ID after the process exits, and
   `pkill -f` also matches Node A of any other acceptance work directory. The
   helpers record the start time and the command line next to the PID, as
   `ps -o lstart= -o command= -p <pid>` prints them, and check both before every
   signal. A process that does not match is not signalled: the helper says so and
   clears the record. The Runtime child of Node A also ends when its stdio closes.

3. Look at the broker's view five seconds later, then wait for the client:

   ```sh
   sleep 5
   "$T4_BIN/gnostic" inspect list --config "$T4_WORK/node-b.json"
   wait $CLIENT; echo "client exit: $?"
   cat "$T4_WORK/kill-client.log"
   ```

   Expected output of `inspect list`: only Node B's Workspace. Node A's
   Timelines and Runtime instance are gone from discovery after five seconds.

   Expected output of the client:

   ```text
   client exit: 1
   [+  5s] initialize: protocolVersion=2
   [+  5s] session/resume: sessionId=<session-id> timeline=<timeline-id>
   [+  5s] session/prompt 1: "long turn [fixture:wait]" clientTurnID=kill-1
   [+  8s] update user_message: "long turn [fixture:wait]"
   [+  8s] update state_update: state=running
   [+  8s] update state_update: state=idle stopReason=error
   [+  8s] session/prompt 1: FAILED code=-32001 message="Provider <node-a-provider> went offline." data={"gnosticCode":"providerOffline"}
   [+  8s] summary: permissionRequests=0 failed=true elapsedSeconds=8
   ```

   The failure names the lost Node: `providerOffline`, with the provider ID of Node
   A. The Turn ends with `stopReason=error`. The five seconds before the first line
   are the start of `gnostic acp`, not a wait.

   The time of the failure can differ between runs. On MQTT, the failure came within a
   second of the kill. On Zenoh, a client learns of the loss about 3 seconds after the
   kill, or up to 45 seconds if it had received no advertisement of Node A yet
   ([0.6.0](../Compatibility/0.6.0.md#a-lost-node-is-noticed-sooner-on-zenoh)). Nodes
   advertise every 10 seconds, and this client is only a few seconds old at the kill.
   In two earlier runs it waited about 41 seconds and printed nothing in that time.
   The `inspect list` command is a new client that starts after the kill, so it must
   not show Node A.

4. Restart Node A and retry the same Turn ID. Gnostic must not send the prompt
   again:

   ```sh
   t4_node_start a "$T4_WORK/node-a.json" "$T4_WORK/state-a"
   t4_client --resume "$T4_WORK/session.json" --prompt 'long turn [fixture:wait]' \
       --client-turn-id kill-1 --timeout-ms 30000 --no-close
   cat "$T4_WORK/fixture/prompts.log"
   ```

   Expected output:

   ```text
   session/prompt 1: "long turn [fixture:wait]" clientTurnID=kill-1
   update user_message: "long turn [fixture:wait]"
   update state_update: state=running
   update state_update: state=idle stopReason=error
   session/prompt 1: FAILED code=-32001 message="The Runtime did not confirm whether it inserted the prompt, and Gnostic does not send it again." data={"gnosticCode":"insertionUnknown"}
   summary: permissionRequests=0 failed=true elapsedSeconds=10
   ```

   `prompts.log` has two lines, the same as before the retry: the warm-up prompt
   and `long turn`. The Runtime did not receive `long turn` a second time. The
   retry returned the recorded state `insertionUnknown` and nothing else. A new
   Turn ID on the same Timeline works:

   ```sh
   t4_client --resume "$T4_WORK/session.json" --prompt 'after the failure' \
       --client-turn-id after-1 --timeout-ms 30000 --no-close | tail -3
   ```

   Expected output ends with `update state_update: state=idle stopReason=end_turn`.

5. Kill the Workspace Node while a Workspace tool call is in flight.

   Step 4 restarted Node A while Node B kept running. Attach the Workspace again, so
   that this step does not depend on the recovery of the attachment (finding 6), and
   check that a Workspace Turn works:

   ```sh
   T4_SESSION_TIMELINE_ID=$(t4_session_timeline "$T4_WORK/session.json") sh -c "$T4_ATTACH_CMD"
   t4_client --resume "$T4_WORK/session.json" --prompt 'read it [fixture:workspace-tool]' \
       --client-turn-id ws-check-1 --timeout-ms 60000 --no-close | tail -1
   ```

   Expected output: `attached workspace ...` and then `summary: permissionRequests=0
   failed=false elapsedSeconds=6`.

   A call to a healthy Node B finishes in milliseconds, so freeze Node B to hold
   the call open. `t4_kill_during_call` freezes it (`kill -STOP`) while the client
   still connects. Node A then forwards the call to a Node that cannot answer, so the
   call is in flight and stays there until something ends it. The fixture
   Runtime lists the Workspace tools just before the call, so the function waits for
   that entry in `mcp.log`, waits two more seconds, and kills Node B. The wait
   for the entry ends after 30 seconds (set `T4_WAIT_SECONDS` to change it). If the
   client fails first, no call starts, or the call returns before the kill, the
   function resumes Node B, prints why, and fails. If you interrupt it, it kills Node B rather than leave it frozen.
   Your shell may print a `Killed` line for the Node B job:

   ```sh
   rm -f "$T4_WORK/fixture/mcp.log"
   t4_client --resume "$T4_WORK/session.json" --prompt 'read it [fixture:workspace-tool]' --client-turn-id ws-kill-1 \
       --timeout-ms 120000 --elapsed --no-close > "$T4_WORK/ws-client.log" 2>&1 &
   CLIENT=$!
   t4_kill_during_call "$T4_WORK/ws-client.log" b 2
   wait $CLIENT; echo "client exit: $?"
   cat "$T4_WORK/ws-client.log"
   echo "--- the Runtime's gateway requests:"; cat "$T4_WORK/fixture/mcp.log"
   t4_journal_summary "$(t4_session_timeline "$T4_WORK/session.json")" | tail -3
   ```

   Expected output:

   ```text
   node b frozen (SIGSTOP)
   node b killed (SIGKILL, pid <pid>) 2 seconds into the Workspace call
   client exit: 1
   [+  5s] initialize: protocolVersion=2
   [+  5s] session/resume: sessionId=<session-id> timeline=<timeline-id>
   [+  5s] session/prompt 1: "read it [fixture:workspace-tool]" clientTurnID=ws-kill-1
   [+ 10s] update user_message: "read it [fixture:workspace-tool]"
   [+ 10s] update state_update: state=running
   [+ 10s] update state_update: state=idle stopReason=error
   [+ 15s] session/prompt 1: FAILED code=-32001 message="The serve rejected the operation: The Turn failed. (acpAgentFailure, status 500)."
   [+ 15s] summary: permissionRequests=0 failed=true elapsedSeconds=15
   --- the Runtime's gateway requests:
   {"method":"initialize","outcome":"success","httpStatus":200}
   {"method":"tools/list","outcome":"success","httpStatus":200,"toolCount":2}
   {"method":"tools/call","outcome":"json-rpc-error","httpStatus":200,"errorCode":-32003,"errorCategory":"unclassified"}
    38 seq=38 turnCompleted completed
    39 seq=39 turnAdmitted
    40 seq=40 turnCompleted failed
   ```

   What each side saw. The Runtime's call hung for about 5 seconds, with
   no sign that Node B had gone. Then the Runtime received the
   JSON-RPC error -32003 as a normal tool failure (`mcp.log`, category
   `unclassified`). The fixture Runtime throws on any tool failure, so the Turn
   failed. This fixture reports a running Turn only after its tool call, so the client
   got `state=running` and `state=idle stopReason=error` at that moment, and
   the final failure five seconds later as a generic `acpAgentFailure` (500). The
   journal holds `turnAdmitted` and `turnCompleted failed`, and nothing else for the Turn: no code, no reason, and no mention of the Workspace.
   Discovery no longer listed Node B's Workspace when the client finished, but
   nothing links that to the Turn. The same result appears when Node B stays
   frozen and is not killed. The step shows a clean terminal failure and no
   re-execution, but the client and the journal cannot tell a lost Workspace Node
   from a Runtime failure (finding 7, [#740](https://github.com/phynics/Gnostic/issues/740)). A real Runtime may handle the failed tool
   call and finish the Turn. With the fixture the Turn always fails.

6. Stop only the broker while a Turn is routed, with both Nodes up. Node B was
   killed in step 5, so start it first. The `[fixture:wait]` Turn stays open on the
   Runtime for 20 seconds. Stop the broker as soon as the Runtime has the prompt,
   and start it again ten seconds later:

   ```sh
   t4_node_start b "$T4_WORK/node-b.json" "$T4_WORK/state-b"
   sleep 3
   BEFORE=$(wc -l < "$T4_WORK/fixture/prompts.log" | tr -d ' ')
   t4_client --resume "$T4_WORK/session.json" --prompt 'broker turn [fixture:wait]' \
       --client-turn-id broker-1 --timeout-ms 150000 --elapsed --no-close > "$T4_WORK/broker-client.log" 2>&1 &
   CLIENT=$!
   t4_wait_prompts "$BEFORE" 30 && { t4_broker_stop; sleep 10; t4_broker_start; }
   wait $CLIENT; echo "client exit: $?"
   cat "$T4_WORK/broker-client.log"
   echo "prompts.log lines before and after: $BEFORE / $(wc -l < "$T4_WORK/fixture/prompts.log" | tr -d ' ')"
   ```

   Expected output:

   ```text
   broker stopped
   zenoh broker online at 127.0.0.1:7447 (pid <pid>)
   client exit: 1
   [+  5s] initialize: protocolVersion=2
   [+  5s] session/resume: sessionId=<session-id> timeline=<timeline-id>
   [+  5s] session/prompt 1: "broker turn [fixture:wait]" clientTurnID=broker-1
   <time> warning me.atkn.gnostic.serve.transport: [GnosticCore] broker connection lost
   ...
   [+  6s] update user_message: "broker turn [fixture:wait]"
   [+  6s] update state_update: state=running
   [+  6s] update state_update: state=idle stopReason=error
   [+  6s] session/prompt 1: FAILED code=-32001 message="Provider <node-a-provider> went offline." data={"gnosticCode":"providerOffline"}
   [+  6s] summary: permissionRequests=0 failed=true elapsedSeconds=6
   prompts.log lines before and after: <n> / <n+1>
   ```

   The failure can take one of two forms. Usually the client gets `providerOffline`,
   as above, although Node A still runs. The client can also see its connection close
   first, with `FAILED code= message="ACP connection closed"`. In both cases the ACP
   subprocess ends. It can also print `Error: The Zenoh router connection was lost.`,
   or `Error: The MQTT broker connection was lost.` on MQTT.
   Node A can still complete the admitted Turn.
   Allow the Turn to finish. Check both Node logs for broker loss and recovery,
   then inspect discovery and the Timeline:

   ```sh
   sleep 25
   grep -E 'broker connection (lost|regained)' "$T4_WORK/logs/a.log" "$T4_WORK/logs/b.log"
   t4_journal_summary "$(t4_session_timeline "$T4_WORK/session.json")" | tail -5
   "$T4_BIN/gnostic" inspect list --config "$T4_WORK/node-a.json"
   ```

   Each Node should log `broker connection lost` and `broker connection regained`.
   Discovery should list Node A's Runtime and Node B's Workspace again. Node A
   should journal `turnCompleted completed` even though the client lost its
   observation. Retry with the same Turn ID while both original Nodes are running:

   ```sh
   t4_client --resume "$T4_WORK/session.json" --prompt 'broker turn [fixture:wait]' --client-turn-id broker-1 --timeout-ms 60000 --no-close
   echo "prompts.log lines: $(wc -l < "$T4_WORK/fixture/prompts.log" | tr -d ' ')"
   ```

   Expected output ends with the recorded Turn and `failed=false`:

   ```text
   session/prompt 1: "broker turn [fixture:wait]" clientTurnID=broker-1
   update user_message: "broker turn [fixture:wait]"
   update state_update: state=idle stopReason=end_turn
   session/prompt 1: accepted messageId=acp:user:broker-1
   summary: permissionRequests=0 failed=false elapsedSeconds=5
   prompts.log lines: <n+1>
   ```

   The retry returns the outcome that Node A recorded, `completed`, and `prompts.log`
   gains no line. Gnostic never sent the prompt a second time.

The mechanics of the drill pass. The retry of the same Turn ID returns
`insertionUnknown` for a Turn the Runtime may not have inserted, and the recorded
outcome for a Turn that completed. `prompts.log` gains no line for any retry. The
Timeline accepts a new Turn after each restart.

#552 also asks for a clear distinction between the disappearance of a remote Node,
transport uncertainty, and a final Gnostic Turn failure. The client and the journal
show this:

| What happened | What the client sees | What the journal holds |
| --- | --- | --- |
| Node A killed mid-Turn | `providerOffline` (-32001), within a second on MQTT, and after 3 to 41 seconds on Zenoh | Not inspected. The retry returns `insertionUnknown` |
| Broker stopped, both Nodes up, Turn completes | `providerOffline` (-32001), or only a closed ACP connection. The ACP subprocess ends | `turnCompleted completed` |
| Workspace Node killed mid-call | `acpAgentFailure` (500), about 10 seconds after the call | `turnCompleted failed`, no reason |
| Runtime fails by itself (not part of this drill) | `acpAgentFailure` (500) | `turnCompleted failed`, no reason |

The first two rows can have the same code. They differ in the ACP subprocess: it ends
when the broker is lost, and it keeps running when only Node A is lost. A retry with
the same Turn ID gives the outcome in both cases. The last two rows are the same for
the client and for the journal. Findings 7 and 8 record these gaps.

## Drill 5: Send large content

This drill checks content above the 2 KiB Axoloty payload limit. Three limits
apply, and each one fails in a defined way.

Drill 4 left Node A and Node B running. Stop both and start them again, with
the `large` variant for Node A. Its Workspace tool reads `large.txt`, which is
6,200 bytes. `t4_node_start` refuses to start a Node whose recorded process is
still alive (the record holds the start time and command line, so a recycled process
ID is not mistaken for the Node), and a Node that you forgot to stop cannot run twice:

```sh
t4_node_stop a; t4_node_stop b
rm -f "$T4_WORK/fixture/starts.log" "$T4_WORK/fixture/resumes.log" "$T4_WORK/fixture/prompts.log"
t4_node_start b "$T4_WORK/node-b.json" "$T4_WORK/state-b"
t4_node_start a "$T4_WORK/node-a.large.json" "$T4_WORK/state-a"
PADDING=$(node -e 'process.stdout.write("p".repeat(1300))')
t4_client --on-session "$T4_ATTACH_CMD" --prompt "[fixture:workspace-tool] $PADDING" --text-totals \
	--print-max 60 --state-file "$T4_WORK/session.json" --no-close
```

`--text-totals` adds a line with the number of bytes of reply text that the client
received. Expected output. The first update is the prompt echo. The reply arrives in
several chunks and holds the whole file:

```text
session/prompt 1: "[fixture:workspace-tool] ppppppppppppppppppppppppppppppppppp…(1325 chars)"
update user_message: "[fixture:workspace-tool] ppppppppppppppppppppppppppppppppppp…(1325 chars)"
update state_update: state=running
update agent_message_chunk: "fixture "
update agent_message_chunk: "reply: [fixture:workspace-tool] pppppppppppppppppppppppppppp…(800 chars)"
update agent_message_chunk: "pppppppppppppppppppppppppppppppppppppppppppppppppppppppppppp…(808 chars)"
update agent_message_chunk: "xxxxxxxxxxxxx\\nline 010 xxxxxxxxxxxxxxxxxxxxx\\nline 011 xxxx…(826 chars)"
update agent_message_chunk: "xxxxxxxxxxxxxxxxxxx\\nline 036 xxxxxxxxxxxxxxxxxxxxx\\nline 03…(826 chars)"
...
update agent_message_chunk: "90 xxxxxxxxxxxxxxxxxxxxx\\nline 191 xxxxxxxxxxxxxxxxxxxxx\\nli…(346 chars)"
update tool_call_update: Inspect fixture input status=pending
update tool_call_update: Inspect fixture input status=completed
update state_update: state=idle stopReason=end_turn
session/prompt 1: accepted messageId=<message-id>
session/prompt 1: agent text 7543 bytes in 11 chunks
summary: permissionRequests=0 failed=false elapsedSeconds=7
```

The chunk count and sizes can differ by a few bytes, because the split follows the
byte limit of the wire. Compare the live text with the journal:

```sh
t4_journal_text "$(t4_session_timeline "$T4_WORK/session.json")"
```

Expected output:

```text
journal seq=9 agent_message_chunk 8 bytes
journal seq=10 agent_message_chunk 7535 bytes
journal: agent text 7543 bytes in 2 chunks
```

The live client received all 7,543 bytes, in 11 chunks, and the journal holds the
same 7,543 bytes in two records. A Runtime message longer than the wire limit is
split on the live path and kept whole in the journal. Nothing is cut.

Then send a prompt over the 65,536-byte limit:

```sh
t4_client --resume "$T4_WORK/session.json" \
	--prompt "$(node -e 'process.stdout.write("q".repeat(70000))')" \
	--client-turn-id big-1 --print-max 40 --timeout-ms 30000 --no-close
cat "$T4_WORK/fixture/prompts.log"
```

Expected output:

```text
session/prompt 1: "qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqq…(70000 chars)" clientTurnID=big-1
update user_message: "qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqq…(70000 chars)"
update state_update: state=running
update state_update: state=idle stopReason=error
session/prompt 1: FAILED code=-32602 message="The prompt exceeds the maximum size the …(80 chars)" data={"gnosticCode":"promptTooLarge"}
```

`prompts.log` shows one line for the whole drill: the first prompt. The oversized
prompt never reached the Runtime. Check that the Timeline still works:

```sh
t4_client --resume "$T4_WORK/session.json" --prompt 'still alive' --timeout-ms 30000 | tail -3
```

Expected output ends with `summary: permissionRequests=0 failed=false`.

What the drill shows:

| Content | Limit | Behavior |
| --- | --- | --- |
| A prompt | 65,536 bytes | Gnostic rejects a larger prompt with `promptTooLarge` (-32602) before it admits or sends the Turn. It does not truncate. |
| A Workspace tool result | 65,536 bytes of text | `large.txt` arrives whole. The `filesystem` Workspace cuts a longer result and ends it with a `[truncated: ...]` line, which names the offset to continue with. The model sees that line. This drill does not reach the limit; `FilesystemWorkspaceTests` does. |
| A Runtime update | About 800 bytes of text per live update | Node A journals the whole update (7,535 bytes here). The live stream splits the text into several updates of about 800 bytes each, and the client receives all of it. See finding 3. |

The Timeline journal is not subject to the wire limits, because Node A writes it
to disk on the owning Node.

The drill passes when a larger prompt is rejected by name and never reaches the
Runtime, the reply holds the whole Workspace file, and the client
receives as many bytes of the Runtime update as the journal holds. Finding 3, which
found that the live update lost text without a marker, did not reproduce.

## Repeat Drill 1 with an external Runtime

The fixture Runtime proves the path but calls no model. Run the journey again
with an ACP v2 Runtime that you use, such as an adapter for a coding agent. The
recorded run used Codex ACP 2.18.0 with DeepSeek V4.1 Flash
([#684](https://github.com/phynics/Gnostic/issues/684)). [Its settings](#settings-for-codex-acp-with-deepseek)
are after the steps.
Do this after Drill 5, in the same shell. With `container-shell.sh`, the Runtime, its
login data and the variable with its key must be inside the container.

1. Stop Node A and set the Runtime's command. `args` and `env` are JSON text, and
   `set-secret` reads the value from standard input. Replace the path, the arguments
   and the name of the key. Some Runtimes need an argument for ACP, for example
   `'["acp"]'`:

   ```sh
   t4_node_stop a
   "$T4_BIN/gnostic" config backend set "$T4_RUNTIME_ID" command /path/to/acp-runtime --config "$T4_WORK/node-a.json"
   "$T4_BIN/gnostic" config backend set "$T4_RUNTIME_ID" args '[]' --config "$T4_WORK/node-a.json"
   "$T4_BIN/gnostic" config backend set "$T4_RUNTIME_ID" env '{}' --config "$T4_WORK/node-a.json"
   printf '%s' "$PROVIDER_API_KEY" | "$T4_BIN/gnostic" config backend set-secret "$T4_RUNTIME_ID" env-secret.PROVIDER_API_KEY --config "$T4_WORK/node-a.json"
   ```

2. Start Node A with this manifest and run one Turn. A real model can need longer
   than the default limit:

   ```sh
   t4_node_start a "$T4_WORK/node-a.json" "$T4_WORK/state-a"
   t4_client --on-session "$T4_ATTACH_CMD" \
       --prompt 'Use the Workspace tool read_file to read note.txt, and repeat its text' \
       --client-turn-id external-1 --state-file "$T4_WORK/external.json" --timeout-ms 300000 \
       --print-max 1000
   ```

3. Check that the answer contains `T4 note: the remote Workspace answered.` It can be
   split over several updates. Check also that a `tool_call_update` line names the
   Workspace tool `read_file`, because a Runtime can use its own file tools instead.
   Gnostic asks no question. A `permission request` line comes from the Runtime.

4. Record the Runtime, its version, the model and the result. A Turn that ends
   normally shows that the Runtime uses ACP version 2, because a Node refuses other
   versions. The line `initialize: protocolVersion=2` is about `gnostic acp`, not
   about the Runtime.

### Settings for Codex ACP with DeepSeek

These settings call the model `deepseek-v4.1-flash` through OpenCode Go. You need an
OpenCode Go key. OpenCode itself cannot be the Runtime: version 2.6.7 answers a
request for ACP version 2 with version 1.

1. Install the adapter in a directory that the container can read:

   ```text
   npm install --prefix <dir> @agentclientprotocol/codex-acp@2.18.0
   ```

2. Write `config.toml` in a directory of its own, `<codex-home>`. Codex also writes
   its session records there. Create an empty directory `<home>` too, so that Codex does
   not read the skills and settings in your home folder:

   ```toml
   tool_output_token_limit = 25000
   model = "deepseek-v4.1-flash"
   model_provider = "opencode-go"
   web_search = "disabled"

   [model_providers.opencode-go]
   name = "OpenCode Go"
   base_url = "https://opencode.ai/inference/go/openai/v1"
   env_key = "OPENCODE_API_KEY"
   wire_api = "responses"

   [features]
   shell_tool = false
   unified_exec = false
   shell_snapshot = false
   view_image = false
   apps = false
   plugins = false
   multi_agent = false
   browser_use = false
   browser_use_external = false
   computer_use = false
   in_app_browser = false
   image_generation = false
   hooks = false
   memories = false
   external_agent_memory_import = false

   [analytics]
   enabled = false
   ```

   `tool_output_token_limit` must stand above the first section. Without it, Codex cuts
   a large Workspace file before the model sees it. `[features]` turns off the tools of
   Codex itself, so the model can read only what the Workspace shares. The read-only
   mode below does not do that: it stops changes, but its shell can still read your files.

3. In step 1 of the section above, use these values:

   | Setting | Value |
   | --- | --- |
   | `command` | The path that `command -v node` prints |
   | `args` | `["<dir>/node_modules/@agentclientprotocol/codex-acp/dist/index.js"]` |
   | `env` | `{"CODEX_HOME":"<codex-home>","HOME":"<home>","NO_BROWSER":"1","MODEL_PROVIDER":"opencode-go","INITIAL_AGENT_MODE":"read-only"}` |
   | `set-secret` | `env-secret.OPENCODE_API_KEY`, with the key on standard input |

The recorded run used these settings on macOS with `0.6.0-rc.4` and Codex 0.180.0. It
took 5 seconds. The client printed no permission request, and the answer was `T4 note:
the remote Workspace answered.` A second Turn read a file of 60,000 bytes, and the model
named a word from its middle. The session records of Codex named only the model
`deepseek-v4.1-flash` and the provider `opencode-go`. With `0.6.0-rc.3`, which does not
mark the tools with `readOnlyHint`, the same version of Codex asked before every call in
this mode.

## Clean up

```sh
t4_node_stop a; t4_node_stop b; t4_broker_stop
rm -rf "$T4_WORK"
```

If a process does not stop, run `t4_node_kill <name>`. It checks the recorded start
time and command line first, so it never signals a process that is not yours.

## Record the result

Paste these into the release issue, which is
[#930](https://github.com/phynics/Gnostic/issues/930) for 0.6.0:

- `git rev-parse HEAD` and `"$T4_BIN/gnostic" --version`.
- The operating system, `uname -m`, and the core count.
- Whether Node A stayed responsive with more live sessions than cores (Drill 1
  step 4).
- The output of each drill, and which findings you reproduced.
- The transport, and the versions of Axoloty and of the Zenoh router (`zenohd
  --version`) or MQTT broker.
- The Runtime: the fixture, or an external Runtime with its version and the model
  name.

## Findings from the proof runs

Four findings came out of the first proof runs of this runbook, and four more out of
the run on `7e2947f` (2026-11-02). The last column gives the state after the runs on
`fbb273f` and on `0.6.0-rc.2` (2026-12-31). The runs for `0.6.0-rc.2` found the ninth.
The runs on `0.6.0-rc.4`, `0.6.0-rc.5` and `0.6.0` (2027-01-01) found nothing new in the drills.
The macOS run on `0.6.0-rc.2` gave the same results for findings 2, 7, 8 and 9.
The other findings were not checked there.

| Finding | Earlier proof run | Linux, `7e2947f` | Linux, `fbb273f` and `0.6.0-rc.2` |
| --- | --- | --- | --- |
| 1. A Node stalls when blocked threads fill the Swift concurrency pool | Critical on 4 cores | Not reproduced | Not reproduced |
| 2. A Node killed during a Turn fails the client only at the prompt timeout | Important | Not reproduced | Not reproduced. The failure came after at most about 41 seconds |
| 3. The live stream cuts a Runtime message to 800 bytes without a marker | Important | Not reproduced | Not reproduced |
| 4. `gnostic serve` does not flush `gnostic serve online` to a file | Minor | Reproduced | Reproduced |
| 5. `make shell` does not open a shell | | Reproduced (repository tooling) | Not checked |
| 6. A restarted Node A loses the Workspace tools of a resumed session | | New, Important | Fixed ([#739](https://github.com/phynics/Gnostic/issues/739)), checked by an automated test and not by these drills |
| 7. The client and the journal cannot tell a lost Workspace Node from a Runtime failure | | New, Important | Reproduced. Open in [#740](https://github.com/phynics/Gnostic/issues/740), after 0.6.0 |
| 8. Nodes never rejoin a restarted broker, and the client cannot tell broker loss from Node loss | | New, Critical for operation | Rejoin fixed ([#738](https://github.com/phynics/Gnostic/issues/738)). The client can still get `providerOffline` for a broker loss |
| 9. `gnostic acp` can lose input that needs more than one read | | Not seen | New, Critical. Fixed in `0.6.0-rc.2` ([#1014](https://github.com/phynics/Gnostic/issues/1014)) |

1. **A Node stalls when blocked threads fill the Swift concurrency pool
   (resolved by #695 and #711).** The earlier runs stalled on a 4-core host: a
   manifest with two Timelines did not come online, the first Turn on a
   `session/new` Timeline never reached the Runtime, and `workspace.attach` timed
   out with 504. The runs on `7e2947f` used no workaround on a 4-core machine.
   Node A loaded nine manifest Timelines in about one second. Seven live sessions
   with Workspace gateways, more than the two that stalled the earlier build, each
   attached the Workspace and completed a Turn, with the fixture Runtime and with
   the reference Runtime. The proof did not run the earlier commit again for
   comparison. The stall itself comes from the first proof run and from the
   regression test that #695 added. The workaround flag in the fixtures is removed.

2. **A Node killed during a Turn failed the client only at the prompt timeout
   (resolved for the Node A kill).** The earlier client waited about 300 seconds
   and got a generic `callTimedOut` (504). On `7e2947f` the client got
   `providerOffline` (-32001) within a second of the kill, with the
   `stopReason=error` update. After a restart, the retry of the same Turn ID
   returns `insertionUnknown` and the prompt is not sent again. On `fbb273f` the
   same failure came about 41 seconds after the kill, within the documented limit
   of 45 seconds. On `0.6.0-rc.2` it came after about 3 seconds on Zenoh and within a
   second on MQTT. The other loss cases are findings 7 and 8.

3. **The live update stream cut a Runtime message to 800 bytes without a marker
   (resolved by #706).** On `7e2947f` the live client received all 2,463 bytes of
   a reply, in five updates, and the journal held the same 2,463 bytes.

4. **`gnostic serve` does not flush its `gnostic serve online` line when its
   output is a file (Minor, open).** The line appears in the log only when the
   Node exits. `Scripts/runner-smoke.sh` works around it with `stdbuf`, which
   macOS lacks. `t4.sh` waits for the `advertised objects` log line instead.

5. **`make shell` does not open a shell (Minor, repository tooling).**
   `.devcontainer/lock.sh` and `.devcontainer/run-container.sh` each run their
   command in a background job. A background job of a non-interactive shell has no
   stdin and no terminal, so `bash` exits at once. The README repeats the command
   in its flaky-test recipe. This runbook uses `container-shell.sh` instead. The
   fix is to keep stdin and add `-it` when stdin is a terminal, in both scripts.

6. **A restarted Node A lost the Workspace tools of a resumed session (resolved by
   #741).** Reproduction on `7e2947f`: with both Nodes running and a session
   that has the Workspace attached, stop and start Node A (Node B keeps running),
   then resume the session and send `read it [fixture:workspace-tool]`. The
   fixture Runtime sees zero tools and fails the Turn with `acpAgentFailure` (500).
   With the reference Runtime, the model gets `The requested tool 'call_tool' could
   not be found` and no permission request appears. The journal still holds
   `workspaceAttached network`, and `inspect list` still shows the Workspace. The
   Workspace stays unusable for that session until you attach it again with
   `gnostic-workspace-attach`, or restart Node B. Waiting did not help (tested up to
   20 seconds). It persists across further Turns once re-attached. #741 fixed this for
   [#739](https://github.com/phynics/Gnostic/issues/739) and added a two-Node test.

7. **The client and the journal cannot tell a lost Workspace Node from a Runtime
   failure (Important, product).** Step 5 of Drill 4: a Workspace call in flight at
   the kill ends after about 5 seconds with the JSON-RPC error -32003 for the
   Runtime, and the Turn fails with `acpAgentFailure` (500). The journal holds
   `turnCompleted failed` with no reason. Nothing in the Turn names the Workspace. Tracked in
   [#740](https://github.com/phynics/Gnostic/issues/740).

8. **Nodes never rejoined a restarted broker, and the client could not tell a broker
   loss from a Node loss (resolved by #742).** Reproduction on `7e2947f`: start the
   broker and both Nodes, run `t4_broker_stop; sleep 2; t4_broker_start`, then
   `gnostic inspect list`. It prints `(no advertised objects)`, forever (watched for
   three and a half minutes), although both `gnostic serve` processes are still
   running and write no log line. Only a restart of both Nodes recovers. A Turn that
   is running when the broker stops completes on Node A and is journaled
   `completed`, while the client has already been told `providerOffline` and
   `stopReason=error`. The failure code is the one for a killed Node, so the client
   cannot tell the two apart, and it does not learn that the Turn may still
   finish. The retry by Turn ID, after the Nodes restart, returns the recorded
   `completed` outcome, and the Runtime gets no second prompt. #742 fixed the rejoin for
   [#738](https://github.com/phynics/Gnostic/issues/738). On `fbb273f` both Nodes logged
   `broker connection regained` when the broker was back, and the client reported the
   lost router. In the four runs for `0.6.0-rc.2`, two on each transport, both Nodes
   rejoined again, but the client got `providerOffline`. The code alone therefore does
   not separate a broker loss from a Node loss. The retry by Turn ID returned the
   recorded `completed` outcome each time.

9. **`gnostic acp` could lose input that needs more than one read (resolved by
   #1013).** The first run for `0.6.0-rc.2` got no answer to the oversized prompt of
   Drill 5. In repeats, 11 of 15 such prompts got no answer, on Zenoh and on MQTT.
   After the fix, 48 of 48 were refused with `promptTooLarge`. The fault is older
   than Axoloty 1.10.0
   ([#1014](https://github.com/phynics/Gnostic/issues/1014)).
