# ADR 0023 — Limits for hosts and agents, questions by Runtimes

## Status

Accepted. Owner decisions D103 and D104 in
[#1018](https://github.com/phynics/Gnostic/issues/1018), 2027-01-01. 0.6.0
delivers the host's part. The level for each agent follows in
[#1019](https://github.com/phynics/Gnostic/issues/1019) with the first Workspace
tool that can change files ([#953](https://github.com/phynics/Gnostic/issues/953)).

## Context

Until `0.6.0-rc.3`, the Workspace gateway asked the client before each Workspace
call. In the first run with a real model, one question about the code caused 10 to
20 requests. The Runtime asked its own question about the same calls, because
nothing told it that they only read. The manifest key `node.approvalMode` promised
a policy, and no code read it.

## Decision

Permissions belong to hosts and agents. Runtimes handle the detail.

| Who | What it decides | Granularity |
| --- | --- | --- |
| Host: the Node that owns the files | What it shares, which paths are cordoned off, and later whether a Workspace can be changed | Per Workspace |
| Agent: a Runtime instance | The most it may do with Workspaces: nothing, read or change (#1019) | One level per agent |
| Runtime | Every question about a file, a command or a call, and how long an answer lasts | The Runtime's own rules |

1. **Two separate limits.** A call needs both to allow it. A host keeps no list of
   agents, and an agent's level names no host.
2. **Gnostic asks no question of its own.** The gateway checks attachment, status
   and tool membership, and then calls the tool. Gnostic still carries each
   permission request of a Runtime to the client, and the answer back
   ([ADR 0019](0019-acp-v2-protocol-baseline.md) §4).
3. **The gateway tells the Runtime what a tool does.** It sends the MCP annotation
   `readOnlyHint`. The value comes from `requiresPermission`, which now means that
   the tool can change something. A call to such a tool needs an active Turn, so a
   late call cannot change anything after a cancellation.
4. **A host can cordon off paths.** `node.cordonedPaths` lists absolute paths. The
   Node refuses a Workspace whose root is such a path, lies inside one, or contains
   one. It compares the files themselves, so a link or another spelling does not get
   past it. It does not recognize a Workspace that contains the path only through
   another mount of the same folder; the host then lists both paths. A path that
   cannot be checked counts as refused. The Node checks when
   it starts. `gnostic config` checks when it adds or changes a Workspace.
5. **The cordon covers Workspaces only.** The start folder of a Runtime keeps its
   own list, `projectRoots`.
6. **`node.approvalMode` and `--approve-mode` are removed.**

## Consequences

- Attaching a Workspace is the consent to read it. Everything in it can reach the
  model provider without a question, such as an `.env` file. Share a smaller folder
  to prevent that.
- If a Runtime is set to never ask, nobody asks. For a tool that can change files,
  only the limits of the host and the agent remain. Until #1019 exists, no release
  build has such a tool.
- A Timeline journal records the decisions that a Runtime asked for. A Workspace
  call without a question leaves only the tool updates that the Runtime sends.
- The limits are policy between participants that trust each other. A host has no
  proof of which agent calls it
  ([#780](https://github.com/phynics/Gnostic/issues/780)).
- No limit constrains the Runtime's own file and shell tools. They run with the
  rights of its process owner ([ADR 0021](0021-gnostic-v0-5-architecture-reconciliation.md),
  security scope).

## Rejected alternatives

- **A permission in Gnostic with stored answers** for each Workspace of each
  Timeline. It repeats what Runtimes already do, and adds state that the operator
  has to list and revoke.
- **A list of agents on each host.** Each new agent would need a change on each host,
  and the host cannot prove who calls.
- **A cordon inside a shared Workspace.** It hides a part of a tree from every tool,
  which is more code to get wrong. Share a smaller folder instead.
- **Making `approvalMode: deny` work.** A Workspace that nobody may use does not need
  an entry in the manifest.

## Fitness checks

- `WorkspaceMCPGatewayConformanceTests` covers the annotation and the call without a
  question.
- `CLIConfigurationTests` covers the cordon: links, missing paths, similar names and
  parent folders. `BackendCompositionTests` covers the refusal by the Node.
- `TwoNodeMQTTIntegrationTests` reads from another Node and requires that no
  permission request appears.
