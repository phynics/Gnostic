# ACP Runtime integration

Every Runtime hosted by Gnostic v0.5 runs as a separate process and uses ACP
v2 over stdio. Gnostic does not load provider-specific model or tool loops
inside the host process. A Runtime owns its identity, instructions, model and
tool semantics, and lifecycle; Gnostic connects to and orchestrates it.

## Configure a Runtime process

Each configured Runtime instance uses the `acp-client` backend kind. Set the
path to its ACP executable and provide its arguments as a JSON array:

```sh
gnostic config backend set <runtime-uuid> command /path/to/acp-runtime
gnostic config backend set <runtime-uuid> args '["--stdio"]'
gnostic config validate
gnostic serve
```

The command starts one ACP process per configured Runtime instance. Runtime
model selection and provider credentials belong to that Runtime's own
configuration. Gnostic does not accept host-side `provider` or `model` keys
for ACP Runtime execution.

`gnostic config backend keys <runtime-uuid>` lists the settings accepted by
the selected backend. `gnostic doctor` checks the manifest and the configured
local environment before startup. Use `gnostic config validate` after every
manifest edit; it reports the failing key and its path.

## Read Workspace tools

Gnostic passes the Workspace tools of a Timeline as one HTTP MCP server named
`gnostic-workspaces`. To support tools that change during a session, a Runtime
must do one of these:

- Request `tools/list` again for each Turn.
- Handle `session/resume` for an active session as ACP v2 describes: replace the
  MCP servers, connect to them again, and keep the conversation. Gnostic sends
  this request before the next Turn and changes the server URL each time. The
  earlier URL also stays valid.

The gateway does not send `notifications/tools/list_changed`.

## Host implementation boundary

The Node's Runtime supervisor uses an internal adapter contract. The
production ACP adapter owns process launch, stdio framing, session setup, and
recovery. Host SPI registration serves composition and test fixtures. A new
Runtime integration must implement ACP v2 in an independent process and use
the `acp-client` configuration.

Tests may register an in-process echo adapter to exercise generic lifecycle
behavior. That fixture does not represent a production Runtime kind or an
approved architecture exception.
