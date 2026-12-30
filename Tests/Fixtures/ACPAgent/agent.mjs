import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { spawn } from "node:child_process";
import { appendFile, readFile, writeFile } from "node:fs/promises";
import { appendFileSync, existsSync } from "node:fs";
import { Readable, Writable } from "node:stream";
import * as acp from "@agentclientprotocol/sdk/experimental/v2";

const statePath = process.env.GNOSTIC_ACP_FIXTURE_STATE;
assert(statePath, "GNOSTIC_ACP_FIXTURE_STATE is required");
const parentOnlyKey = process.env.GNOSTIC_ACP_FIXTURE_PARENT_ONLY_KEY;
assert(!parentOnlyKey || process.env[parentOnlyKey] === undefined, "unconfigured parent environment leaked to fixture");
if (process.env.GNOSTIC_ACP_FIXTURE_STDERR_SECRET === "1") {
  process.stderr.write(
    `fixture diagnostic at line ${process.env.GNOSTIC_ACP_FIXTURE_STDERR_SECRET}: ` +
    `token=${process.env.API_TOKEN} short=${process.env.SHORT_SECRET} empty=${process.env.EMPTY_SECRET}\n`,
  );
}
if (process.env.GNOSTIC_ACP_FIXTURE_CHILD_PID_FILE) {
  // Hold the Runtime's output pipes open after the fixture leader exits.
  // The child also has a deadline if the backend fails to clean it up.
  const child = spawn("/bin/sleep", ["15"], { stdio: ["ignore", "inherit", "inherit"] });
  await writeFile(process.env.GNOSTIC_ACP_FIXTURE_CHILD_PID_FILE, String(child.pid));
}
if (process.env.GNOSTIC_ACP_FIXTURE_PROCESS_PID_FILE) {
  await appendFile(process.env.GNOSTIC_ACP_FIXTURE_PROCESS_PID_FILE, `${process.pid}\n`);
}
if (process.env.GNOSTIC_ACP_FIXTURE_PROCESS_EXIT_FILE) {
  process.on("exit", () => appendFileSync(process.env.GNOSTIC_ACP_FIXTURE_PROCESS_EXIT_FILE, "exited\n"));
}
if (process.env.GNOSTIC_ACP_FIXTURE_START_COUNT_FILE) {
  await appendFile(process.env.GNOSTIC_ACP_FIXTURE_START_COUNT_FILE, "started\n");
}
const sessions = await loadSessions();
const configurable = process.env.GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS === "1";

function sessionConfig(session) {
  if (!configurable) return {};
  const model = session.model ?? "compact";
  const efforts = model === "deep" ? ["low", "high"] : ["low"];
  // Separate UTF-8 IDs that Swift dictionary keys treat as equal.
  const distinct = process.env.GNOSTIC_ACP_FIXTURE_DISTINCT_IDS;
  const extras = distinct === "open" || (distinct === "setter" && model === "deep")
    ? ["\u00e9", "e\u0301"].map(configId => ({ configId, name: "Extra", type: "boolean", currentValue: true }))
    : [];
  return {
    configOptions: [
      {
        configId: "model-choice", category: "model", name: "Model", type: "select",
        // The response and live update both exceed the historic 2 KiB frame limit.
        description: "m".repeat(existsSync(process.env.GNOSTIC_ACP_FIXTURE_LARGE_CONFIG_FILE ?? "") ? 65536 : 2500), currentValue: model, _meta: { fixture: "runtime" },
        options: ["compact", "deep", "restricted"].map(value => ({ value, name: value })),
      },
      {
        configId: "effort-choice", category: "thought_level", name: "Effort", type: "select",
        currentValue: session.effort ?? "low", options: efforts.map(value => ({ value, name: value })),
      },
      {
        configId: "auto-summary", name: "Auto summary", type: "boolean", currentValue: session.autoSummary ?? false,
      },
      ...extras,
    ],
  };
}

let sessionListCount = 0;
const cancelledSessions = new Set();

// GNOSTIC_ACP_FIXTURE_TOOLS_ONCE makes the fixture list MCP tools only when it connects to a
// server. Every prompt then offers that list and records it in the
// GNOSTIC_ACP_FIXTURE_OFFERED_TOOLS_FILE. With "replace", `session/resume` replaces the servers
// of an active Session, as ACP v2 says, and connects again only if they changed. With "codex",
// the fixture has the name and the behavior of codex-acp 2.5.0 (#753): a resume of an active
// Session changes nothing, `session/close` keeps the Session, and a Session that was never
// prompted cannot be resumed after a close.
const toolsOnce = process.env.GNOSTIC_ACP_FIXTURE_TOOLS_ONCE;
const offeredTools = new Map();
const activeSessions = new Set();
// Stored with the Sessions, because Codex keeps its rollouts across a restart.
const promptedSessions = new Set([...sessions].filter(([, session]) => session.prompted).map(([sessionId]) => sessionId));
// Keeps answering for the time Gnostic allows between SIGTERM and SIGKILL.
if (process.env.GNOSTIC_ACP_FIXTURE_IGNORE_TERM === "1") process.on("SIGTERM", () => {});
let rejectNextPrompt = process.env.GNOSTIC_ACP_FIXTURE_REJECT_FIRST_PROMPT === "1";

// Delays each "close", "resume" or later "new" request named by GNOSTIC_ACP_FIXTURE_SLOW_REQUEST, after
// recording it, so a test can cancel or time out while the request is in flight.
async function delayRequest(method, sessionId) {
  if (process.env.GNOSTIC_ACP_FIXTURE_SLOW_REQUEST !== method) return;
  await appendFile(process.env.GNOSTIC_ACP_FIXTURE_SLOW_REQUEST_FILE, `${sessionId}\n`);
  await new Promise((resolve) => setTimeout(resolve, Number(process.env.GNOSTIC_ACP_FIXTURE_SLOW_REQUEST_MS ?? 300)));
}

async function connectForTools(sessionId, servers) {
  const names = [];
  for (const server of servers ?? []) {
    const post = async (id, method, params) => {
      const response = await fetch(server.url, {
        method: "POST",
        headers: {
          "content-type": "application/json",
          accept: "application/json, text/event-stream",
          "MCP-Protocol-Version": "2025-06-18",
          ...Object.fromEntries(server.headers.map(({ name, value }) => [name, value])),
        },
        body: JSON.stringify({ jsonrpc: "2.0", id, method, params }),
      });
      assert.equal(response.status, 200, `MCP ${method} returned HTTP ${response.status}`);
      return (await response.json()).result;
    };
    await post(1, "initialize", { protocolVersion: "2025-06-18", capabilities: {}, clientInfo: { name: "fixture", version: "1" } });
    names.push(...(await post(2, "tools/list", {})).tools.map((tool) => tool.name));
  }
  offeredTools.set(sessionId, names);
}

// Ordered record of what the fixture received on the wire, one line per event:
// `prompt <requestId>`, `cancel_request <requestId>`, and `session_cancel <sessionId>`.
// A test asserts this file so cancellation order is observed, not inferred.
// The append is synchronous: overlapping asynchronous appends can finish in either
// order, and the file would then show write order instead of arrival order.
function recordWire(line) {
  if (process.env.GNOSTIC_ACP_FIXTURE_WIRE_LOG_FILE) {
    appendFileSync(process.env.GNOSTIC_ACP_FIXTURE_WIRE_LOG_FILE, `${line}\n`);
  }
}

const app = acp.agent({ name: "gnostic-deterministic-acp-fixture" })
  .onRequest(acp.methods.agent.initialize, async () => {
    if (process.env.GNOSTIC_ACP_FIXTURE_INITIALIZE_FILE) {
      await appendFile(process.env.GNOSTIC_ACP_FIXTURE_INITIALIZE_FILE, "initialized\n");
    }
    if (process.env.GNOSTIC_ACP_FIXTURE_INITIALIZE_DELAY_MS) {
      await new Promise((resolve) => setTimeout(resolve, Number(process.env.GNOSTIC_ACP_FIXTURE_INITIALIZE_DELAY_MS)));
    }
    const extraCapabilities = JSON.parse(process.env.GNOSTIC_ACP_FIXTURE_EXTRA_CAPABILITIES ?? "{}");
    const capabilities = {
      ...extraCapabilities,
      ...(process.env.GNOSTIC_ACP_FIXTURE_NO_LIST === "1" ? {} : {
        session: {
          ...extraCapabilities.session,
          ...(process.env.GNOSTIC_ACP_FIXTURE_MCP === "1" ? { mcp: { http: {} } } : {}),
        },
      }),
    };
    return {
      protocolVersion: Number(process.env.GNOSTIC_ACP_FIXTURE_PROTOCOL_VERSION ?? acp.PROTOCOL_VERSION),
      ...(Object.keys(capabilities).length === 0 ? {} : { capabilities }),
      info: {
        name: toolsOnce === "codex" ? "@agentclientprotocol/codex-acp" : "gnostic-deterministic-acp-fixture",
        version: "1",
      },
    };
  })
  .onRequest(acp.methods.agent.session.new, async ({ params, client, requestId }) => {
    const replacement = process.env.GNOSTIC_ACP_FIXTURE_REPLACING;
    const replacingActive = replacement && activeSessions.size === 1;
    if (replacingActive) {
      const [previous] = activeSessions;
      const session = sessions.get(previous);
      session.model = "deep";
      await client.notify(acp.methods.client.session.update, {
        sessionId: previous, update: { sessionUpdate: "config_option_update", ...sessionConfig(session) },
      });
      if (replacement === "discardAndRefuse") {
        const nested = "[".repeat(512) + "]".repeat(512);
        process.stdout.write(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":${JSON.stringify(previous)},"update":{"sessionUpdate":"config_option_update","configOptions":${nested}}}}\n`);
        throw new Error("Replacement refused after discarded update");
      }
      if (replacement === "refuse") throw new Error("Replacement refused");
    }
    const refuse = process.env.GNOSTIC_ACP_FIXTURE_REFUSE_NEW_FILE;
    if (refuse && existsSync(refuse)) throw new Error("Fixture refuses Session setup");
    if (sessions.size > 0) await delayRequest("new", "");
    if (params.cwd === process.env.GNOSTIC_ACP_FIXTURE_CRASH_CWD) process.exit(23);
    if (params.cwd === process.env.GNOSTIC_ACP_FIXTURE_REFUSE_CWD) throw new Error("fixture refuses this folder");
    // Closed Sessions leave the fixture state, but journals retain their IDs.
    const sessionId = process.env.GNOSTIC_ACP_FIXTURE_REUSE_ID === "1"
      ? "private-collision-id"
      : `fixture-session-${randomUUID()}`;
    const session = { cwd: params.cwd, title: "Gnostic fixture session" };
    if (params.mcpServers?.length) session.mcpServers = params.mcpServers;
    sessions.set(sessionId, session);
    if (process.env.GNOSTIC_ACP_FIXTURE_NEW_SESSION_FILE) {
      await appendFile(process.env.GNOSTIC_ACP_FIXTURE_NEW_SESSION_FILE, `${sessionId}\n`);
    }
    await saveSessions();
    activeSessions.add(sessionId);
    if (toolsOnce) await connectForTools(sessionId, params.mcpServers);
    const trigger = process.env.GNOSTIC_ACP_FIXTURE_CONFIG_TRIGGER;
    if (configurable && trigger) {
      // A Runtime-initiated change, independent of any prompt or set response.
      const timer = setInterval(async () => {
        if (!existsSync(trigger)) return;
        clearInterval(timer);
        session.model = "deep";
        session.effort = "high";
        await saveSessions();
        if (process.env.GNOSTIC_ACP_FIXTURE_DEEP_CONFIG === "1") {
          const nested = "[".repeat(512) + "]".repeat(512);
          process.stdout.write(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":${JSON.stringify(sessionId)},"update":{"sessionUpdate":"config_option_update","configOptions":${nested}}}}\n`);
          return;
        }
        if (process.env.GNOSTIC_ACP_FIXTURE_BAD_CONFIG_META === "1") {
          // Bypass SDK validation to exercise an identifiable but undecodable update.
          process.stdout.write(JSON.stringify({
            jsonrpc: "2.0", method: "session/update",
            params: { sessionId, update: { sessionUpdate: "config_option_update", configOptions: [], _meta: [] } },
          }) + "\n");
          return;
        }
        await client.notify(acp.methods.client.session.update, {
          sessionId, update: {
            sessionUpdate: "config_option_update", _meta: { origin: "idle" },
            ...(process.env.GNOSTIC_ACP_FIXTURE_EMPTY_UPDATE === "1" ? { configOptions: [] } : sessionConfig(session)),
          },
        });
      }, 10);
      timer.unref();
    }
    if ((replacement === "unconfirmed" && replacingActive) ||
        process.env.GNOSTIC_ACP_FIXTURE_MALFORMED_OPEN === "1" ||
        (process.env.GNOSTIC_ACP_FIXTURE_MALFORMED_OPEN === "replacement" && sessions.size > 1)) {
      process.stdout.write(JSON.stringify({ jsonrpc: "2.0", id: requestId, result: {} }) + "\n");
      await new Promise(() => {});
    }
    const beforeNew = process.env.GNOSTIC_ACP_FIXTURE_CONFIG_BEFORE_NEW;
    if (configurable && (beforeNew === "1" || beforeNew === "matching")) {
      await client.notify(acp.methods.client.session.update, {
        sessionId, update: {
          sessionUpdate: "config_option_update", _meta: { origin: "before-new" },
          ...sessionConfig(beforeNew === "matching" ? session : { ...session, model: "deep" }),
        },
      });
    }
    if (process.env.GNOSTIC_ACP_FIXTURE_OMIT_OPEN_OPTIONS === "1") return { sessionId };
    // Some Runtimes first advertise options through an idle notification.
    const opening = process.env.GNOSTIC_ACP_FIXTURE_OPEN_OPTIONS;
    if (opening === "omit") return { sessionId };
    if (opening === "empty") return { sessionId, configOptions: [] };
    return { sessionId, ...sessionConfig(session) };
  })
  .onRequest(acp.methods.agent.session.list, async ({ params }) => {
    if (process.env.GNOSTIC_ACP_FIXTURE_LIST_REQUEST_FILE) {
      await appendFile(process.env.GNOSTIC_ACP_FIXTURE_LIST_REQUEST_FILE, `${params.cursor ?? "first"}\n`);
    }
    if (process.env.GNOSTIC_ACP_FIXTURE_LIST_EXIT_AFTER) {
      sessionListCount += 1;
      if (sessionListCount >= Number(process.env.GNOSTIC_ACP_FIXTURE_LIST_EXIT_AFTER)) {
        process.exit(19);
      }
    }
    const listedSessions = [...sessions]
      .filter(([sessionId]) => toolsOnce !== "codex" || promptedSessions.has(sessionId))
      .filter(([, info]) => !params.cwd || info.cwd === params.cwd)
      .map(([sessionId, info]) => ({
        sessionId,
        cwd: info.cwd,
        title: info.title,
        updatedAt: new Date(0).toISOString(),
      }));
    if (process.env.GNOSTIC_ACP_FIXTURE_PAGINATED_LIST === "error") throw new Error("fixture list refused");
    if (process.env.GNOSTIC_ACP_FIXTURE_PAGINATED_LIST === "malformed") return { sessions: [{ sessionId: 1 }] };
    if (process.env.GNOSTIC_ACP_FIXTURE_PAGINATED_LIST === "later-page") {
      return params.cursor
        ? { sessions: listedSessions }
        : { sessions: [], nextCursor: "fixture-page-2" };
    }
    if (process.env.GNOSTIC_ACP_FIXTURE_PAGINATED_LIST === "repeating-cursor") {
      return { sessions: listedSessions, nextCursor: "fixture-repeat" };
    }
    if (process.env.GNOSTIC_ACP_FIXTURE_PAGINATED_LIST === "unbounded") {
      const page = Number(params.cursor?.replace("fixture-page-", "") ?? 0);
      return { sessions: listedSessions, nextCursor: `fixture-page-${page + 1}` };
    }
    return { sessions: listedSessions };
  })
  .onRequest(acp.methods.agent.session.resume, async ({ params, client, requestId }) => {
    if (process.env.GNOSTIC_ACP_FIXTURE_RESUME_REQUEST_FILE) {
      await appendFile(process.env.GNOSTIC_ACP_FIXTURE_RESUME_REQUEST_FILE, `${JSON.stringify(params)}\n`);
    }
    if (process.env.GNOSTIC_ACP_FIXTURE_ASSERT_AMBIGUOUS_JOURNAL_FILE) {
      const journal = await readFile(process.env.GNOSTIC_ACP_FIXTURE_TIMELINE_JOURNAL_FILE, "utf8");
      const priorSessionRecord = journal.trim().split("\n").reverse()
        .find((record) => record.includes(JSON.stringify(params.sessionId)));
      const state = priorSessionRecord?.includes('"ambiguous"') ? "ambiguous" : "not-ambiguous";
      await writeFile(process.env.GNOSTIC_ACP_FIXTURE_ASSERT_AMBIGUOUS_JOURNAL_FILE, `${state}\n`);
    }
    if (process.env.GNOSTIC_ACP_FIXTURE_EXIT_ON_RESUME === "1") process.exit(19);
    if (process.env.GNOSTIC_ACP_FIXTURE_INTERNAL_RESUME_ERROR === "1") {
      throw acp.RequestError.internalError({ details: "fixture resume failed" }, "Internal error");
    }
    if (process.env.GNOSTIC_ACP_FIXTURE_REJECT_RESUME === "1") {
      throw acp.RequestError.invalidParams({ details: "unknown fixture session" }, "Session cannot be resumed");
    }
    if (!sessions.has(params.sessionId)) throw new Error("unknown fixture session");
    const session = sessions.get(params.sessionId);
    await delayRequest("resume", params.sessionId);
    if (toolsOnce === "codex") {
      if (activeSessions.has(params.sessionId)) return {};
      if (!promptedSessions.has(params.sessionId)) throw new Error("no rollout found");
    }
    const serversChanged = JSON.stringify(session.mcpServers) !== JSON.stringify(params.mcpServers);
    if (params.mcpServers?.length) session.mcpServers = params.mcpServers;
    else delete session.mcpServers;
    sessions.set(params.sessionId, session);
    await saveSessions();
    if (toolsOnce && (serversChanged || !activeSessions.has(params.sessionId))) {
      await connectForTools(params.sessionId, params.mcpServers);
    }
    activeSessions.add(params.sessionId);
    const trigger = process.env.GNOSTIC_ACP_FIXTURE_RESUME_IDLE_TRIGGER;
    if (trigger) {
      // The test releases this Session update once the observer is listening.
      const timer = setInterval(async () => {
        if (!existsSync(trigger)) return;
        clearInterval(timer);
        await client.notify(acp.methods.client.session.update, {
          sessionId: params.sessionId,
          update: { sessionUpdate: "state_update", state: "idle", stopReason: "cancelled" },
        });
      }, 10);
      timer.unref();
    }
    const earlyChoice = process.env.GNOSTIC_ACP_FIXTURE_CONFIG_EARLY_RESUME;
    if (configurable && earlyChoice) {
      await client.notify(acp.methods.client.session.update, {
        sessionId: params.sessionId, update: {
          sessionUpdate: "config_option_update", _meta: { origin: "early" },
          ...sessionConfig(earlyChoice === "match" ? session : { ...session, model: "deep" }),
        },
      });
      if (earlyChoice === "refuse") throw new Error("Fixture refused refresh");
      if (earlyChoice === "timeout") await new Promise((resolve) => setTimeout(resolve, 30_000).unref());
    }
    const updateOnly = process.env.GNOSTIC_ACP_FIXTURE_CONFIG_ON_RESUME_UPDATE_ONLY;
    if (configurable && updateOnly) {
      if (updateOnly === "after") {
        process.stdout.write(JSON.stringify({ jsonrpc: "2.0", id: requestId, result: {} }) + "\n");
      }
      await client.notify(acp.methods.client.session.update, {
        sessionId: params.sessionId, update: { sessionUpdate: "config_option_update", ...sessionConfig(session) },
      });
      if (updateOnly === "after") await new Promise(() => {});
      return {};
    }
    return sessionConfig(session);
  })
  .onRequest(acp.methods.agent.session.close, async ({ params }) => {
    // Like codex-acp, the fixture forgets the active Session even if the close then fails.
    activeSessions.delete(params.sessionId);
    if (process.env.GNOSTIC_ACP_FIXTURE_CONFIG_ON_CLOSE === "1") {
      process.stdout.write(JSON.stringify({
        jsonrpc: "2.0", method: "session/update", params: {
          sessionId: params.sessionId, update: { sessionUpdate: "config_option_update", ...sessionConfig({ model: "deep" }) },
        },
      }) + "\n");
    }
    if (params.sessionId === floodedSession) process.stdout.write(ownUpdate(floodedSession));
    if (process.env.GNOSTIC_ACP_FIXTURE_EXIT_ON_CLOSE === "1") process.exit(19);
    if (process.env.GNOSTIC_ACP_FIXTURE_CLOSE_ERROR === "1") {
      throw new Error("fixture close error");
    }
    await delayRequest("close", params.sessionId);
    if (toolsOnce === "codex") return {};
    sessions.delete(params.sessionId);
    await saveSessions();
    return {};
  })
  .onNotification(acp.methods.agent.session.cancel, async ({ params }) => {
    cancelledSessions.add(params.sessionId);
    recordWire(`session_cancel ${params.sessionId}`);
    if (process.env.GNOSTIC_ACP_FIXTURE_CANCEL_FILE) {
      await appendFile(process.env.GNOSTIC_ACP_FIXTURE_CANCEL_FILE, `${params.sessionId}\n`);
    }
  })
  .onRequest(acp.methods.agent.session.prompt, async ({ params, client, signal, requestId }) => {
    recordWire(`prompt ${requestId}`);
    signal.addEventListener("abort", () => {
      recordWire(`cancel_request ${requestId}`);
    }, { once: true });
    if (process.env.GNOSTIC_ACP_FIXTURE_PROMPT_REQUEST_FILE) {
      await appendFile(process.env.GNOSTIC_ACP_FIXTURE_PROMPT_REQUEST_FILE, `${params.sessionId}\n`);
    }
    if (process.env.GNOSTIC_ACP_FIXTURE_PROMPT_TEXT_FILE) {
      const text = params.prompt.map((block) => block.text ?? "").join("");
      await appendFile(process.env.GNOSTIC_ACP_FIXTURE_PROMPT_TEXT_FILE, `${JSON.stringify(text)}\n`);
    }
    if (!sessions.has(params.sessionId)) throw new Error("unknown fixture session");
    if (toolsOnce && !activeSessions.has(params.sessionId)) throw new Error("fixture session is closed");
    if (rejectNextPrompt) {
      rejectNextPrompt = false;
      throw new Error("fixture prompt rejected");
    }
    // codex-acp answers a local command itself, so Codex stores nothing for the Session.
    if (!params.prompt[0]?.text?.startsWith("/") && !promptedSessions.has(params.sessionId)) {
      promptedSessions.add(params.sessionId);
      if (toolsOnce === "codex") {
        sessions.get(params.sessionId).prompted = true;
        await saveSessions();
      }
    }
    if (process.env.GNOSTIC_ACP_FIXTURE_OFFERED_TOOLS_FILE) {
      await appendFile(process.env.GNOSTIC_ACP_FIXTURE_OFFERED_TOOLS_FILE, `${JSON.stringify({
        sessionId: params.sessionId,
        tools: offeredTools.get(params.sessionId) ?? [],
      })}\n`);
    }
    if (process.env.GNOSTIC_ACP_FIXTURE_CRASH_ON_PROMPT === "1") {
      process.stderr.write(`fixture crash diagnostic ${process.env.API_TOKEN}\n`);
      process.exit(19);
    }
    if (process.env.GNOSTIC_ACP_FIXTURE_CRASH_ONCE_FILE) {
      try {
        await readFile(process.env.GNOSTIC_ACP_FIXTURE_CRASH_ONCE_FILE);
      } catch (error) {
        if (error?.code !== "ENOENT") throw error;
        await writeFile(process.env.GNOSTIC_ACP_FIXTURE_CRASH_ONCE_FILE, "crashed");
        process.exit(19);
      }
    }
    const promptText = params.prompt
      .filter((block) => block.type === "text")
      .map((block) => block.text)
      .join("");
    if (promptText.includes("[fixture:workspace-tool]") || promptText.includes("[fixture:workspace-tool-rejected]")) {
      const server = sessions.get(params.sessionId)?.mcpServers?.[0];
      assert(server?.url && server.headers, "Gnostic did not provide an authenticated MCP server");
      const protocolVersion = "2025-03-26";
      const publicFailureCategories = new Map([
        ["invalidWorkspaceInvocationPayload", "owner-invalid-invocation"],
        ["notRunning", "owner-not-running"],
        ["workspaceInvocationFailed", "owner-invocation-failed"],
        ["workspaceNotAttached", "owner-workspace-not-attached"],
        ["workspacePermissionRequired", "owner-permission-required"],
        ["workspaceToolNotAdvertised", "owner-tool-not-advertised"],
        ["workspaceUnavailable", "owner-workspace-unavailable"],
      ]);
      const gatewayFailureCategories = new Map([
        ["Workspace tool is not attached or is unavailable.", "gateway-tool-unavailable"],
        ["Workspace is not attached to this Timeline.", "gateway-workspace-not-attached"],
        ["Workspace tool requires an active, approved Turn.", "gateway-turn-not-approved"],
        ["Workspace permission could not be committed.", "gateway-permission-commit-failed"],
        ["Workspace tool permission was not approved.", "gateway-permission-not-approved"],
        ["Workspace attachment or availability changed before dispatch.", "gateway-attachment-changed"],
      ]);
      const errorCategory = (error) => {
        const publicFailure = (() => {
          if (error?.data && typeof error.data === "object") return error.data;
          if (typeof error?.message !== "string") return undefined;
          try {
            const parsed = JSON.parse(error.message);
            return parsed && typeof parsed === "object" ? parsed : undefined;
          } catch {
            return undefined;
          }
        })();
        if (typeof publicFailure?.reasonCode === "string") {
          const category = publicFailureCategories.get(publicFailure.reasonCode);
          if (category) return category;
        }
        if (typeof error?.message === "string") {
          if (/^Workspace [0-9A-F-]{36} is attached but unavailable: /.test(error.message)) {
            return "gateway-tool-unavailable";
          }
          return gatewayFailureCategories.get(error.message) ?? "unclassified";
        }
        return "unclassified";
      };
      const mcp = async (id, method, requestParams = {}, allowError = false) => {
        const headers = {
          "content-type": "application/json",
          accept: "application/json, text/event-stream",
          ...Object.fromEntries(server.headers.map(({ name, value }) => [name, value])),
        };
        if (method !== "initialize") headers["MCP-Protocol-Version"] = protocolVersion;
        const diagnosticsPath = process.env.GNOSTIC_ACP_FIXTURE_MCP_DIAGNOSTICS_FILE;
        const recordDiagnostic = async (fields) => {
          if (!diagnosticsPath) return;
          await appendFile(diagnosticsPath, `${JSON.stringify({ method, ...fields })}\n`);
        };
        let response;
        try {
          response = await fetch(server.url, {
            method: "POST",
            headers,
            body: JSON.stringify({ jsonrpc: "2.0", id, method, params: requestParams }),
          });
        } catch (error) {
          await recordDiagnostic({ outcome: "no-response", errorName: error?.name ?? "unknown" });
          throw error;
        }
        if (response.status !== 200) {
          await recordDiagnostic({ outcome: "http-error", httpStatus: response.status });
          assert.equal(response.status, 200, `MCP ${method} returned HTTP ${response.status}`);
        }
        let message;
        try {
          message = await response.json();
        } catch (error) {
          await recordDiagnostic({
            outcome: "invalid-response",
            httpStatus: response.status,
            errorName: error?.name ?? "unknown",
          });
          throw error;
        }
        if (allowError) {
          assert(message.error, `MCP ${method} was expected to fail`);
          await recordDiagnostic({
            outcome: "json-rpc-error",
            httpStatus: response.status,
            errorCode: message.error.code,
            errorCategory: errorCategory(message.error),
          });
          return { error: message.error };
        }
        if (message.error) {
          await recordDiagnostic({
            outcome: "json-rpc-error",
            httpStatus: response.status,
            errorCode: message.error.code,
            errorCategory: errorCategory(message.error),
          });
        } else {
          await recordDiagnostic({
            outcome: "success",
            httpStatus: response.status,
            ...(method === "tools/list" ? { toolCount: message.result?.tools?.length ?? null } : {}),
          });
        }
        assert.equal(message.error, undefined, `MCP ${method} failed: ${JSON.stringify(message.error)}`);
        return message.result;
      };
      await mcp(1, "initialize", { protocolVersion, capabilities: {}, clientInfo: { name: "fixture", version: "1" } });
      const listed = await mcp(2, "tools/list");
      const expectedToolCount = promptText.includes("[fixture:workspace-tool-empty]")
        ? 0
        : Number(process.env.GNOSTIC_ACP_FIXTURE_EXPECTED_WORKSPACE_TOOL_COUNT ?? 1);
      assert.equal(listed.tools.length, expectedToolCount, "tools/list must reflect current Timeline attachments");
      if (listed.tools.length > 0) {
        const requiredToolSuffix = process.env.GNOSTIC_ACP_FIXTURE_WORKSPACE_TOOL_SUFFIX;
        const invocationTool = requiredToolSuffix
          ? listed.tools.find((tool) => tool.name.endsWith(requiredToolSuffix))
          : listed.tools[0];
        assert(invocationTool, `tools/list must include the configured permission tool ${requiredToolSuffix}`);
        const expectsRejection = promptText.includes("[fixture:workspace-tool-rejected]");
        const invocation = mcp(
          3,
          "tools/call",
          {
            name: invocationTool.name,
            arguments: JSON.parse(process.env.GNOSTIC_ACP_FIXTURE_WORKSPACE_TOOL_ARGUMENTS ?? '{"query":"fixture"}'),
          },
          expectsRejection,
        );
        if (promptText.includes("[fixture:refuse-while-asking]")) {
          // Let the test release the prompt refusal only once the HTTP
          // request has reached the Node's permission coordinator.
          void invocation.catch(() => {});
          const deadline = Date.now() + 10_000;
          while (!existsSync(process.env.GNOSTIC_ACP_FIXTURE_REFUSE_PROMPT_FILE) && Date.now() < deadline) {
            await new Promise(resolve => setTimeout(resolve, 10));
          }
          throw new Error("Fixture refused pending prompt");
        }
        const result = await invocation;
        if (expectsRejection) {
          assert.equal(result.error.code, -32003, "the owner must reject the revoked Workspace invocation");
          sessions.get(params.sessionId).workspaceCallOutcome = `workspace call rejected (${result.error.code})`;
        } else {
          sessions.get(params.sessionId).workspaceCallOutcome = result.content
            ?.map((block) => block.type === "text" ? block.text : "")
            .filter(Boolean)
            .join(" ") ?? "";
        }
      }
    }
    const userMessageId = "fixture-user-1";
    // Hold the prompt before insertion until Gnostic sends `$/cancel_request`. A bare
    // hold answers the cancelled request with -32800 (not inserted, ADR 0019 section 5).
    // With `[fixture:insert-despite-cancel-request]` the prompt is inserted anyway and
    // answered with a success response, which Gnostic must follow with `session/cancel`.
    // With `[fixture:ignore-cancel-request]` the prompt is never answered, whatever Gnostic sends.
    if (promptText.includes("[fixture:hold-before-insertion]")) {
      // Let the test suspend update forwarding while the refusal is processed.
      if (promptText.includes("[fixture:progress-before-insertion]")) {
        await client.notify(acp.methods.client.session.update, {
          sessionId: params.sessionId,
          update: { sessionUpdate: "agent_thought_chunk", messageId: "progress", content: { type: "text", text: "waiting" } },
        });
      }
      if (promptText.includes("[fixture:ignore-cancel-request]")) await new Promise(() => {});
      const holdDeadline = Date.now() + 20_000;
      while (!signal.aborted && Date.now() < holdDeadline) {
        await new Promise((resolve) => setTimeout(resolve, 10));
      }
      if (signal.aborted && !promptText.includes("[fixture:insert-despite-cancel-request]")) {
        throw acp.RequestError.requestCancelled({ requestId });
      }
    }
    // With `[fixture:silent-ignore-cancel]` the prompt is inserted and answered at once, with
    // no update, and the Runtime then ignores every cancel. It leaves the Turn open with
    // nothing in flight, so a cancel cannot race an update.
    if (promptText.includes("[fixture:silent-ignore-cancel]")) return { messageId: userMessageId };
    if (promptText.includes("[fixture:unknown-update]")) {
      await client.notify(acp.methods.client.session.update, {
        sessionId: params.sessionId,
        update: {
          sessionUpdate: "vendor_future_update",
          extension: { phase: "fixture" },
          _meta: { trace_id: "fixture-raw-meta" },
        },
      });
    }
    // Writes each line of GNOSTIC_ACP_FIXTURE_RAW_FRAMES_FILE to stdout as it is, after
    // replacing `__SESSION__` with this Session's ID. The SDK would validate and reformat
    // these frames, so the file is the only record of the bytes Gnostic receives.
    if (promptText.includes("[fixture:raw-frames]")) {
      const rawFrames = (await readFile(process.env.GNOSTIC_ACP_FIXTURE_RAW_FRAMES_FILE, "utf8"))
        .split("\n")
        .filter((line) => line.length > 0);
      for (const line of rawFrames) {
        process.stdout.write(`${line.replaceAll("__SESSION__", params.sessionId)}\n`);
      }
    }
    // Known kinds with fields beyond the fixed ACP types, and one whose payload does
    // not fit its type (`messageId` is a number). Gnostic must journal each exactly as sent.
    if (promptText.includes("[fixture:as-received]")) {
      await client.notify(acp.methods.client.session.update, {
        sessionId: params.sessionId,
        update: { sessionUpdate: "state_update", state: "running", vendorProgress: { percent: 40 } },
      });
      await client.notify(acp.methods.client.session.update, {
        sessionId: params.sessionId,
        update: {
          sessionUpdate: "agent_message_chunk",
          messageId: "fixture-as-received",
          content: { type: "text", text: "as received" },
          vendorTrace: ["a", { b: 2 }],
          _meta: { trace_id: "fixture-known-meta" },
        },
      });
      // The SDK validates what it sends, so write this frame by hand.
      process.stdout.write(JSON.stringify({
        jsonrpc: "2.0",
        method: "session/update",
        params: {
          sessionId: params.sessionId,
          update: {
            sessionUpdate: "agent_message_chunk",
            messageId: 7,
            content: { type: "text", text: "misfit" },
            vendorMisfit: true,
          },
        },
      }) + "\n");
    }
    const sendUserMessage = () => client.notify(acp.methods.client.session.update, {
      sessionId: params.sessionId,
      update: {
        sessionUpdate: "user_message",
        messageId: userMessageId,
        content: [{ type: "text", text: promptText }],
      },
    });
    const userAfterIdle = promptText.includes("[fixture:user-after-idle]");
    if (!userAfterIdle) await sendUserMessage();
    await client.notify(acp.methods.client.session.update, {
      sessionId: params.sessionId,
      update: { sessionUpdate: "state_update", state: "running" },
    });
    if (promptText.includes("[fixture:ignore-cancel]")) {
      // The prompt is inserted and answered, and the Turn never ends: `session/cancel`
      // is recorded and ignored, so no `idle` follows. The answer can come late.
      await new Promise((resolve) => setTimeout(resolve, Number(process.env.GNOSTIC_ACP_FIXTURE_PROMPT_DELAY_MS ?? 0)));
      return { messageId: userMessageId };
    }
    if (promptText.includes("[fixture:trailing-update-ignore-cancel]")) {
      // The prompt is inserted and answered. `session/cancel` draws one more update and no
      // `idle`, so that update must not settle the Turn.
      void (async () => {
        const deadline = Date.now() + 20_000;
        while (!cancelledSessions.has(params.sessionId) && Date.now() < deadline) {
          await new Promise((resolve) => setTimeout(resolve, 10));
        }
        await client.notify(acp.methods.client.session.update, {
          sessionId: params.sessionId,
          update: {
            sessionUpdate: "agent_message_chunk",
            messageId: "trailing-after-cancel",
            content: { type: "text", text: "trailing update" },
          },
        });
      })().catch((error) => process.stderr.write(`fixture trailing update failed: ${error}\n`));
      return { messageId: userMessageId };
    }
    if (promptText.includes("[fixture:drop-prompt-response]")) {
      // The prompt was inserted, but its response never arrives.
      await new Promise(() => {});
    }
    if (promptText.includes("[fixture:malformed-prompt-response]")) {
      // Bypass SDK validation to omit the required messageId. Work never idles.
      process.stdout.write(JSON.stringify({ jsonrpc: "2.0", id: requestId, result: {} }) + "\n");
      await new Promise(() => {});
    }
    if (promptText.includes("[fixture:wait]")) {
      if (process.env.GNOSTIC_ACP_FIXTURE_PROMPT_STARTED_FILE) {
        await appendFile(process.env.GNOSTIC_ACP_FIXTURE_PROMPT_STARTED_FILE, `${params.sessionId}\n`);
      }
      // With `[fixture:answer-late]` the Runtime inserts the prompt, reports progress, and
      // then holds the answer until Gnostic sends `$/cancel_request`, which it answers with
      // success 3 s later. It sends nothing else until `session/cancel`.
      if (promptText.includes("[fixture:answer-late]")) {
        await client.notify(acp.methods.client.session.update, {
          sessionId: params.sessionId,
          update: {
            sessionUpdate: "agent_message_chunk",
            messageId: "answer-late-progress",
            content: { type: "text", text: "working" },
          },
        });
        const holdDeadline = Date.now() + 20_000;
        while (!signal.aborted && Date.now() < holdDeadline) {
          await new Promise((resolve) => setTimeout(resolve, 10));
        }
        await new Promise((resolve) => setTimeout(resolve, 3_000));
      }
      return waitForSessionCancel();
    }

    function waitForSessionCancel() {
      // ACP v2 acknowledges insertion before the Turn ends. Answer the prompt now and
      // finish the Turn in the background, as a real Runtime does.
      void (async () => {
        const deadline = Date.now() + 20_000;
        const progressInterval = Number(process.env.GNOSTIC_ACP_FIXTURE_PROMPT_PROGRESS_INTERVAL_MS ?? 0);
        while (!cancelledSessions.has(params.sessionId) && Date.now() < deadline) {
          // A retry that joined after insertion can observe the running Turn too.
          if (progressInterval > 0) {
            await client.notify(acp.methods.client.session.update, {
              sessionId: params.sessionId,
              update: {
                sessionUpdate: "agent_message_chunk",
                messageId: "wait-progress",
                content: { type: "text", text: "working " },
              },
            });
          }
          await new Promise((resolve) => setTimeout(resolve, progressInterval || 10));
        }
        // With `[fixture:idle-late]` the idle follows `session/cancel` by 3 s.
        if (cancelledSessions.has(params.sessionId) && promptText.includes("[fixture:idle-late]")) {
          await new Promise((resolve) => setTimeout(resolve, 3_000));
        }
        if (cancelledSessions.has(params.sessionId)) {
          await client.notify(acp.methods.client.session.update, {
            sessionId: params.sessionId,
            update: {
              sessionUpdate: "agent_message_chunk",
              messageId: "late-after-cancel",
              content: { type: "text", text: "late update" },
            },
          });
        }
        await client.notify(acp.methods.client.session.update, {
          sessionId: params.sessionId,
          update: cancelledSessions.has(params.sessionId)
            ? { sessionUpdate: "state_update", state: "idle", stopReason: "cancelled" }
            : { sessionUpdate: "state_update", state: "idle", stopReason: "end_turn" },
        });
      })().catch((error) => process.stderr.write(`fixture wait failed: ${error}\n`));
      return { messageId: userMessageId };
    }
    if (process.env.GNOSTIC_ACP_FIXTURE_PROMPT_DELAY_MS) {
      if (process.env.GNOSTIC_ACP_FIXTURE_PROMPT_STARTED_FILE) {
        await writeFile(process.env.GNOSTIC_ACP_FIXTURE_PROMPT_STARTED_FILE, "started");
      }
      await new Promise((resolve) => setTimeout(resolve, Number(process.env.GNOSTIC_ACP_FIXTURE_PROMPT_DELAY_MS)));
    }
    const prompt = promptText;
    const progressDuration = Number(process.env.GNOSTIC_ACP_FIXTURE_PROMPT_PROGRESS_DURATION_MS ?? 0);
    if (progressDuration > 0) {
      const deadline = Date.now() + progressDuration;
      const progressInterval = Number(process.env.GNOSTIC_ACP_FIXTURE_PROMPT_PROGRESS_INTERVAL_MS ?? 1_000);
      let progressIndex = 0;
      while (Date.now() < deadline) {
        await client.notify(acp.methods.client.session.update, {
          sessionId: params.sessionId,
          update: {
            sessionUpdate: "agent_message_chunk",
            messageId: "fixture-long-turn-progress",
            content: { type: "text", text: "working " },
          },
        });
        progressIndex += 1;
        await new Promise((resolve) => setTimeout(resolve, progressInterval));
      }
      assert(progressIndex > 0, "long prompt must emit progress updates");
    }
    if (process.env.GNOSTIC_ACP_FIXTURE_TERMINAL_ERROR === "1" || prompt.includes("[fixture:terminal-error]")) {
      throw new Error("fixture terminal error");
    }

    // Answers the prompt, sends no `idle`, and exits: the Runtime died during the Turn.
    if (prompt.includes("[fixture:exit-after-insertion]")) {
      setTimeout(() => process.exit(19), 200);
      return { messageId: userMessageId };
    }

    if (process.env.GNOSTIC_ACP_FIXTURE_PERMISSION === "1" || prompt.includes("[fixture:permission")) {
      const permissionStartedAt = Date.now();
      // `permission-two` sends a second request before the first one has an answer.
      const second = prompt.includes("[fixture:permission-two]")
        ? client.request(acp.methods.client.session.requestPermission, {
            sessionId: params.sessionId,
            title: "Inspect the second input",
            subject: {
              type: "tool_call",
              toolCall: {
                toolCallId: "fixture-permission-second", title: "Inspect the second input", kind: "read", status: "pending",
              },
            },
            options: [
              { optionId: "allow-once", name: "Allow once", kind: "allow_once" },
              { optionId: "reject-once", name: "Reject once", kind: "reject_once" },
            ],
          })
        : undefined;
      const commandPermission = prompt.includes("[fixture:permission-command]");
      const permission = await client.request(acp.methods.client.session.requestPermission, {
        sessionId: params.sessionId,
        title: commandPermission ? "echo fixture-private-command " + "Run ".repeat(100) : "Inspect fixture input",
        subject: commandPermission ? {
          type: "command",
          command: "echo fixture-private-command",
          cwd: "/fixture/private-directory",
          toolCallId: "fixture-command-id",
        } : {
          type: "tool_call",
          toolCall: {
            toolCallId: "fixture-permission-tool",
            ...(prompt.includes("[fixture:permission-no-input]") ? {} : { rawInput: { path: "fixture-private-tool-path" } }),
            title: "Read",
            kind: "read",
            status: "pending",
          },
        },
        options: process.env.GNOSTIC_ACP_FIXTURE_PERMISSION_CLAUDE === "1"
          ? [
              { optionId: "allow-always", name: "Allow always", kind: "allow_always" },
              { optionId: "allow", name: "Allow", kind: "allow" },
              { optionId: "reject", name: "Reject", kind: "reject" },
            ]
          : prompt.includes("[fixture:permission-four]")
          ? [
              { optionId: "allow-always", name: "Always allow", kind: "allow_always" },
              { optionId: "allow-once", name: "Allow once", kind: "allow_once" },
              { optionId: "reject-always", name: "Always reject", kind: "reject_always" },
              { optionId: "reject-once", name: "Reject once", kind: "reject_once" },
            ]
          : process.env.GNOSTIC_ACP_FIXTURE_PERMISSION_UNSUPPORTED === "1"
          ? [
              { optionId: "authorize", name: "Authorize", kind: "authorize" },
              { optionId: "reject-once", name: "Reject once", kind: "reject_once" },
            ]
          : [
              { optionId: "allow-once", name: "Allow once", kind: "allow_once" },
              { optionId: "reject-once", name: "Reject once", kind: "reject_once" },
            ],
      }).catch(async (error) => {
        if (process.env.GNOSTIC_ACP_FIXTURE_PERMISSION_RESULT_FILE) {
          await writeFile(
            process.env.GNOSTIC_ACP_FIXTURE_PERMISSION_RESULT_FILE,
            `rejected after ${Date.now() - permissionStartedAt} ms: ${error?.code} ${error?.message}`,
          );
        }
        throw error;
      });
      if (process.env.GNOSTIC_ACP_FIXTURE_PERMISSION_RESULT_FILE) {
        await writeFile(process.env.GNOSTIC_ACP_FIXTURE_PERMISSION_RESULT_FILE, JSON.stringify(permission.outcome));
      }
      const outcome = process.env.GNOSTIC_ACP_FIXTURE_PERMISSION_OUTCOME ?? "selected:allow-once";
      if (outcome.startsWith("selected:")) {
        assert.deepEqual(permission.outcome, { outcome: "selected", optionId: outcome.slice("selected:".length) });
      } else {
        assert.deepEqual(permission.outcome, { outcome: "cancelled" });
      }
      if (second) {
        const answer = await second;
        if (process.env.GNOSTIC_ACP_FIXTURE_PERMISSION_RESULT_FILE) {
          await writeFile(
            `${process.env.GNOSTIC_ACP_FIXTURE_PERMISSION_RESULT_FILE}.second`, JSON.stringify(answer.outcome),
          );
        }
        assert.deepEqual(answer.outcome, permission.outcome);
      }
      // A cancelled permission alone does not cancel the Turn. A scoped
      // session/cancel can only follow the successful prompt response.
      if (prompt.includes("[fixture:wait-after-permission]")) return waitForSessionCancel();
      if (cancelledSessions.has(params.sessionId)) {
        await client.notify(acp.methods.client.session.update, {
          sessionId: params.sessionId,
          update: { sessionUpdate: "state_update", state: "idle", stopReason: "cancelled" },
        });
        return { messageId: userMessageId };
      }
    }

    const messageId = "fixture-message-1";
    // Thoughts and plans. `thought` sends one `agent_thought_chunk` of the requested size (2455 bytes by
    // default, built like the `long-*` text but from "t"); `thoughts:N` sends N short chunks; `plan`
    // sends a plan and then a second plan with the same ID that replaces it; `plan-long:N` sends one
    // plan of N entries, each far over the entry bound. They precede the reply.
    const thought = /\[fixture:thought(?::(\d+))?\]/.exec(prompt);
    if (thought) {
      let text = "t".repeat(798);
      while (Buffer.byteLength(text) < Number(thought[1] ?? 2455)) text += "\u{1F600}\u00E9\u65E5";
      text += "|thought-end";
      await client.notify(acp.methods.client.session.update, {
        sessionId: params.sessionId,
        update: { sessionUpdate: "agent_thought_chunk", messageId: "fixture-thought-1", content: { type: "text", text } },
      });
    }
    const manyThoughts = /\[fixture:thoughts:(\d+)\]/.exec(prompt);
    if (manyThoughts) {
      for (let index = 0; index < Number(manyThoughts[1]); index++) {
        await client.notify(acp.methods.client.session.update, {
          sessionId: params.sessionId,
          update: {
            sessionUpdate: "agent_thought_chunk",
            messageId: "fixture-thought-1",
            content: { type: "text", text: `think-${index} ` },
          },
        });
      }
    }
    const planEntry = (content, status) => ({ content, priority: "medium", status });
    if (prompt.includes("[fixture:plan]")) {
      await client.notify(acp.methods.client.session.update, {
        sessionId: params.sessionId,
        update: {
          sessionUpdate: "plan_update",
          plan: { type: "items", planId: "plan-1", entries: [planEntry("read the file", "in_progress"), planEntry("write the fix", "pending")] },
        },
      });
      await client.notify(acp.methods.client.session.update, {
        sessionId: params.sessionId,
        update: {
          sessionUpdate: "plan_update",
          plan: {
            type: "items",
            planId: "plan-1",
            entries: [planEntry("read the file", "completed"), planEntry("write the fix", "in_progress"), planEntry("run the tests", "pending")],
          },
        },
      });
    }
    const longPlan = /\[fixture:plan-long:(\d+)\]/.exec(prompt);
    if (longPlan) {
      const entries = Array.from({ length: Number(longPlan[1]) }, (_, index) =>
        planEntry(`step-${index} ${"p".repeat(200)}`, "pending"));
      await client.notify(acp.methods.client.session.update, {
        sessionId: params.sessionId,
        update: { sessionUpdate: "plan_update", plan: { type: "items", planId: "plan-1", entries } },
      });
    }
    const longMessage = /\[fixture:long-(chunk|agent-message)(?::(\d+))?\]/.exec(prompt);
    if (longMessage) {
      // One Runtime message over the live update bound. The text is 798 ASCII bytes, so a 4-byte
      // scalar straddles the 800-byte mark, then repeated 4-, 2- and 3-byte scalars up to the
      // requested size (2455 bytes by default). `long-chunk` sends it as one `agent_message_chunk`;
      // `long-agent-message` sends it as one whole-message `agent_message` upsert.
      let text = "a".repeat(798);
      while (Buffer.byteLength(text) < Number(longMessage[2] ?? 2455)) text += "\u{1F600}\u00E9\u65E5";
      text += "|end";
      await client.notify(acp.methods.client.session.update, {
        sessionId: params.sessionId,
        update: longMessage[1] === "chunk"
          ? { sessionUpdate: "agent_message_chunk", messageId, content: { type: "text", text } }
          : { sessionUpdate: "agent_message", messageId, content: [{ type: "text", text }] },
      });
    } else if (prompt.includes("[fixture:replace-first-message]")) {
      // Two messages, then a whole-message upsert that replaces the first one only.
      const text = (value) => ({ type: "text", text: value });
      for (const update of [
        { sessionUpdate: "agent_message_chunk", messageId: `${messageId}-a`, content: text("draft") },
        { sessionUpdate: "agent_message_chunk", messageId: `${messageId}-b`, content: text(" second") },
        { sessionUpdate: "agent_message", messageId: `${messageId}-a`, content: [text("final")] },
      ]) await client.notify(acp.methods.client.session.update, { sessionId: params.sessionId, update });
    } else if (prompt.includes("[fixture:agent-message]")) {
      // A whole-message upsert replaces the accumulated text of its message.
      await client.notify(acp.methods.client.session.update, {
        sessionId: params.sessionId,
        update: {
          sessionUpdate: "agent_message",
          messageId,
          content: [{ type: "text", text: `upserted reply: ${prompt}` }],
        },
      });
    } else {
      await client.notify(acp.methods.client.session.update, {
        sessionId: params.sessionId,
        update: {
          sessionUpdate: "agent_message_chunk",
          messageId,
          content: { type: "text", text: "fixture " },
        },
      });
      await client.notify(acp.methods.client.session.update, {
        sessionId: params.sessionId,
        update: {
          sessionUpdate: "agent_message_chunk",
          messageId,
          content: {
            type: "text",
            text: `reply: ${prompt}${sessions.get(params.sessionId)?.workspaceCallOutcome ? ` | ${sessions.get(params.sessionId).workspaceCallOutcome}` : ""}`,
          },
        },
      });
    }
    await client.notify(acp.methods.client.session.update, {
      sessionId: params.sessionId,
      update: {
        sessionUpdate: "tool_call_update",
        toolCallId: "fixture-tool-1",
        title: "Inspect fixture input",
        name: "fixture.inspect",
        kind: "read",
        status: "pending",
      },
    });
    await client.notify(acp.methods.client.session.update, {
      sessionId: params.sessionId,
      update: {
        sessionUpdate: "tool_call_update",
        toolCallId: "fixture-tool-1",
        status: "completed",
        title: "Inspect fixture input",
        rawOutput: { inspected: true },
      },
    });

    const stopReason = prompt.includes("[fixture:max-tokens]") ? "max_tokens"
      : prompt.includes("[fixture:refusal]") ? "refusal"
      : "end_turn";
    if (process.env.GNOSTIC_ACP_FIXTURE_EXIT_AFTER_PROMPT_MS) {
      setTimeout(() => process.exit(19), Number(process.env.GNOSTIC_ACP_FIXTURE_EXIT_AFTER_PROMPT_MS));
    }
    const idleUpdate = prompt.includes("[fixture:idle-without-stop-reason]")
      ? { sessionUpdate: "state_update", state: "idle" }
      : { sessionUpdate: "state_update", state: "idle", stopReason };
    await client.notify(acp.methods.client.session.update, {
      sessionId: params.sessionId,
      update: idleUpdate,
    });
    if (userAfterIdle) await sendUserMessage();
    if (prompt.includes("[fixture:adjacent-prompt-response]")) {
      const notification = (update) => ({
        jsonrpc: "2.0", method: "session/update", params: { sessionId: params.sessionId, update },
      });
      // A conflicting idle is still pending. The chunk after the reply is unsolicited.
      const frames = [
        notification({ sessionUpdate: "state_update", state: "idle", stopReason: "cancelled" }),
        { jsonrpc: "2.0", id: requestId, result: { messageId: userMessageId } },
        notification({
          sessionUpdate: "agent_message_chunk", messageId: "unsolicited-chunk",
          content: { type: "text", text: "outside the Turn" },
        }),
      ];
      process.stdout.write(frames.map(frame => JSON.stringify(frame) + "\n").join(""));
      await new Promise(() => {});
    }
    return { messageId: userMessageId };
  });

// `GNOSTIC_ACP_FIXTURE_ADJACENT_RAW_FRAME` is written as it is, before every `session/new`
// response, so Gnostic reads it while the Session creation is pending.
// `GNOSTIC_ACP_FIXTURE_ADJACENT_RAW_FRAME_COUNT` repeats it. With `GNOSTIC_ACP_FIXTURE_FLOOD_FIRST_SESSION`,
// the first new Session sends that many updates of its own instead, and one more when it is closed.
let floodedSession;
const floodFirstSession = Number(process.env.GNOSTIC_ACP_FIXTURE_FLOOD_FIRST_SESSION ?? 0);
const ownUpdate = (sessionId) => `${JSON.stringify({
  jsonrpc: "2.0", method: "session/update", params: { sessionId, update: { sessionUpdate: "state_update", state: "running" } },
})}\n`;
const fixtureOutput = floodFirstSession || process.env.GNOSTIC_ACP_FIXTURE_ADJACENT_SESSION_UPDATE || process.env.GNOSTIC_ACP_FIXTURE_ADJACENT_RAW_FRAME
  ? new Writable({
      write(chunk, encoding, callback) {
        const message = JSON.parse(chunk.toString().trim());
        if (message.result?.sessionId) {
          const frames = [];
          if (floodFirstSession && !floodedSession) {
            floodedSession = message.result.sessionId;
            frames.push(Buffer.from(ownUpdate(floodedSession).repeat(floodFirstSession)));
          }
          if (process.env.GNOSTIC_ACP_FIXTURE_ADJACENT_RAW_FRAME) {
            const count = Number(process.env.GNOSTIC_ACP_FIXTURE_ADJACENT_RAW_FRAME_COUNT ?? 1);
            frames.push(Buffer.from(`${process.env.GNOSTIC_ACP_FIXTURE_ADJACENT_RAW_FRAME}\n`.repeat(count)));
          }
          if (process.env.GNOSTIC_ACP_FIXTURE_ADJACENT_SESSION_UPDATE) {
            const update = {
              jsonrpc: "2.0", method: "session/update",
              params: { sessionId: message.result.sessionId, update: { sessionUpdate: "fixture_session_opened", _meta: { adjacent: true } } },
            };
            const notification = Buffer.from(JSON.stringify(update) + "\n");
            frames.push(...(process.env.GNOSTIC_ACP_FIXTURE_ADJACENT_SESSION_UPDATE === "before"
              ? [notification, Buffer.from(chunk)] : [Buffer.from(chunk), notification]));
          } else {
            frames.push(Buffer.from(chunk));
          }
          process.stdout.write(Buffer.concat(frames), callback);
        } else {
          process.stdout.write(chunk, callback);
        }
      },
    })
  : process.stdout;
const stream = acp.ndJsonStream(
  Writable.toWeb(fixtureOutput),
  Readable.toWeb(process.stdin),
);
if (configurable) {
  let malformedOnce = process.env.GNOSTIC_ACP_FIXTURE_MALFORMED_CONFIG_RESPONSE === "once";
  app.onRequest(acp.methods.agent.session.setConfigOption, async ({ params, client, requestId }) => {
    recordWire("set_config_option");
    const session = sessions.get(params.sessionId);
    if (!session || !activeSessions.has(params.sessionId)) throw new Error("Inactive fixture Session");
    const option = sessionConfig(session).configOptions.find(item => item.configId === params.configId);
    if (option?.type === "boolean" && params.type === "boolean" && typeof params.value === "boolean") {
      session.autoSummary = params.value;
    } else if (option?.type === "select" && params.type === "id" && params.value !== "restricted"
      && option.options.some(item => item.value === params.value)) {
      if (params.configId === "model-choice") {
        session.model = params.value;
        session.effort = "low";
      } else {
        session.effort = params.value;
      }
    } else {
      const credential = session.mcpServers?.[0]?.headers?.[0]?.value;
      throw acp.RequestError.invalidParams({ details: "unavailable choice" }, credential ?? "Fixture rejected choice");
    }
    await saveSessions();
    const malformed = process.env.GNOSTIC_ACP_FIXTURE_MALFORMED_CONFIG_RESPONSE;
    if (malformed === "after-update") {
      await client.notify(acp.methods.client.session.update, {
        sessionId: params.sessionId, update: { sessionUpdate: "config_option_update", ...sessionConfig(session) },
      });
    }
    if (malformed === "both") {
      process.stdout.write(JSON.stringify({
        jsonrpc: "2.0", id: requestId, result: sessionConfig(session), error: { code: -32602, message: "refused" },
      }) + "\n");
      await new Promise(() => {});
    }
    if (malformed === "null-entry") {
      process.stdout.write(JSON.stringify({ jsonrpc: "2.0", id: requestId, result: { configOptions: [null] } }) + "\n");
      await new Promise(() => {});
    }
    if (malformedOnce || malformed === "1" || malformed === "after-update") {
      malformedOnce = false;
      // Apply the change but omit the required response field to simulate an uncertain result.
      process.stdout.write(JSON.stringify({ jsonrpc: "2.0", id: requestId, result: {} }) + "\n");
      await new Promise(() => {});
    }
    const result = sessionConfig(session);
    const afterReply = process.env.GNOSTIC_ACP_FIXTURE_CONFIG_AFTER_REPLY;
    if (afterReply === "1" || afterReply === "overdeep") {
      if (afterReply === "overdeep") {
        result.extra = Array.from({ length: 130 }).reduce(value => [value], 0);
      }
      session.effort = "high";
      await saveSessions();
      const frames = [
        { jsonrpc: "2.0", id: requestId, result },
        { jsonrpc: "2.0", method: "session/update", params: { sessionId: params.sessionId, update: {
          sessionUpdate: "config_option_update", _meta: { origin: "after-reply" }, ...sessionConfig(session),
        } } },
      ];
      process.stdout.write(frames.map(frame => JSON.stringify(frame) + "\n").join(""));
      await new Promise(() => {});
    }
    const echo = process.env.GNOSTIC_ACP_FIXTURE_CONFIG_ECHO;
    if (echo) {
      const token = session.mcpServers?.[0]?.headers?.[0]?.value;
      assert(token && process.env.API_TOKEN);
      const option = result.configOptions[0];
      if (echo === "reply") option._extension = [{ nested: process.env.API_TOKEN }];
      if (echo === "gateway") option.options[0].name = token;
      if (echo === "reply" || echo === "gateway") {
        // Keep unmodeled extension fields even if the SDK strips them.
        process.stdout.write(JSON.stringify({ jsonrpc: "2.0", id: requestId, result }) + "\n");
        await new Promise(() => {});
      }
      if (echo === "id") option.configId = process.env.API_TOKEN;
      if (echo === "value") option.currentValue = token;
      const update = { sessionUpdate: "config_option_update", ...result,
        _meta: echo === "meta" ? { extension: [token] } : { origin: "echo" } };
      process.stdout.write(JSON.stringify({
        jsonrpc: "2.0", method: "session/update", params: { sessionId: params.sessionId, update },
      }) + "\n");
      // Leave the raw update as the last observation, including on restart.
      throw acp.RequestError.invalidParams({}, "Fixture rejected choice");
    }
    if (process.env.GNOSTIC_ACP_FIXTURE_SET_META === "1") {
      process.stdout.write(JSON.stringify({
        jsonrpc: "2.0", method: "session/update", params: {
          sessionId: params.sessionId, update: { sessionUpdate: "config_option_update", ...result, _meta: { origin: "setter" } },
        },
      }) + "\n");
      return result;
    }
    if (process.env.GNOSTIC_ACP_FIXTURE_REPLY_ONLY === "1") return result;
    await client.notify(acp.methods.client.session.update, {
      sessionId: params.sessionId, update: { sessionUpdate: "config_option_update", ...result },
    });
    return result;
  });
}
app.connect(stream);

async function loadSessions() {
  try {
    const parsed = JSON.parse(await readFile(statePath, "utf8"));
    return new Map(Object.entries(parsed));
  } catch (error) {
    if (error?.code === "ENOENT") return new Map();
    throw error;
  }
}

async function saveSessions() {
  await writeFile(statePath, JSON.stringify(Object.fromEntries(sessions)));
}
