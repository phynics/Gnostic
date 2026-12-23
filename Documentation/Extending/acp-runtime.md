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

## Configure the reference Runtime

The standalone reference Runtime, `gnostic-pk-runtime`, reads its model
settings from its environment. Set them with the backend's `env` setting, and
store the API key as a secret so that it never appears in `env`:

| Variable | Meaning |
| --- | --- |
| `GNOSTIC_PK_PROVIDER` | `openai` (default) or `openrouter`. |
| `GNOSTIC_PK_API_KEY` | The provider's API key. Required unless `GNOSTIC_PK_SCRIPTED=1`. |
| `GNOSTIC_PK_MODEL` | The model name. Defaults to `gpt-4o-mini` for `openai` and `openai/gpt-4o-mini` for `openrouter`. |
| `GNOSTIC_PK_ENDPOINT` | An absolute `http` or `https` URL that replaces the provider's default endpoint. |
| `GNOSTIC_PK_STATE_DIR` | The directory for the Runtime's session file. |
| `GNOSTIC_PK_SCRIPTED` | `1` selects a scripted model that needs no provider. |

Both providers append `/v1/...` to the endpoint, so a trailing `/v1`, as
provider documentation writes base URLs, is removed first. Then:

- `openrouter` keeps the rest of the path and adds `/api` unless the path
  already ends in `/api`. `https://openrouter.ai/api/v1`,
  `https://openrouter.ai/api`, and `https://openrouter.ai` all reach
  `https://openrouter.ai/api/v1/chat/completions`. A proxy at
  `https://gateway.example/openrouter` is reached at
  `https://gateway.example/openrouter/api/v1/chat/completions`.
- `openai` sends to the endpoint's root, so it accepts no other path. It
  rejects one at startup instead of dropping it.

Neither provider sends a query, a fragment, or credentials in the URL, so an
endpoint with any of them is rejected. The Runtime also stops at startup when
the provider is unknown or the endpoint is not an absolute URL, and its error
names the setting without echoing its value.

```sh
gnostic config backend set <runtime-uuid> command /path/to/gnostic-pk-runtime
gnostic config backend set <runtime-uuid> env '{"GNOSTIC_PK_PROVIDER":"openrouter","GNOSTIC_PK_MODEL":"openrouter/free"}'
printf '%s' "$OPENROUTER_API_KEY" | gnostic config backend set-secret <runtime-uuid> env-secret.GNOSTIC_PK_API_KEY
gnostic config validate
```

## Read Workspace tools

Gnostic passes the Workspace tools of a Timeline as one HTTP MCP server named
`gnostic-workspaces`. To support tools that change during a session, a Runtime
must do one of these:

- Request `tools/list` again for each Turn.
- Handle `session/resume` for an active session as ACP v2 describes: replace the
  MCP servers, connect to them again, and keep the conversation. Gnostic sends
  this request before the next Turn and changes the server URL each time. The
  earlier URL also stays valid.

The gateway does not send `notifications/tools/list_changed`. A session must also
survive `session/close` followed by `session/resume`, which ACP v2 requires.

## Host implementation boundary

The Node's Runtime supervisor uses an internal adapter contract. The
production ACP adapter owns process launch, stdio framing, session setup, and
recovery. Host SPI registration serves composition and test fixtures. A new
Runtime integration must implement ACP v2 in an independent process and use
the `acp-client` configuration.

Tests may register an in-process echo adapter to exercise generic lifecycle
behavior. That fixture does not represent a production Runtime kind or an
approved architecture exception.
