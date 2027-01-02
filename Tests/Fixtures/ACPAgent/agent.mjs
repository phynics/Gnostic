import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { spawn } from "node:child_process";
import { appendFile, readFile, unlink, writeFile } from "node:fs/promises";
import { appendFileSync, existsSync, readFileSync } from "node:fs";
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
// "1" stores the options with the Session, "forget" loses them when the process ends,
// "file" reports the list in GNOSTIC_ACP_FIXTURE_CONFIG_FILE, and
// "oversized" and "malformed" report options that Gnostic cannot offer.
const configurable = process.env.GNOSTIC_ACP_FIXTURE_CONFIG_OPTIONS;
const sessions = await loadSessions();
if (configurable === "forget") for (const session of sessions.values()) delete session.model;

function sessionConfig(session) {
  if (!configurable) return {};
  if (configurable === "oversized") return { configOptions: [{ configId: "large", description: "m".repeat(70_000) }] };
  if (configurable === "malformed") return { configOptions: [{ name: "An option without an ID" }] };
  // The list of a test. A change sets the value of its first option.
  if (configurable === "file") {
    const configOptions = JSON.parse(readFileSync(process.env.GNOSTIC_ACP_FIXTURE_CONFIG_FILE, "utf8"));
    if (session.model !== undefined) configOptions[0].currentValue = session.model;
    return { configOptions };
  }
  const model = session.model ?? "compact";
  const efforts = model === "deep" ? ["low", "high"] : ["low"];
  return {
    configOptions: [
      {
        configId: "model-choice", category: "model", name: "Model", type: "select",
        // The response and live update both exceed the historic 2 KiB frame limit.
        description: "m".repeat(2500), currentValue: model, _meta: { fixture: "runtime" },
        options: ["compact", "deep", "restricted"].map(value => ({ value, name: value })),
      },
      {
        configId: "effort-choice", category: "thought_level", name: "Effort", type: "select",
        currentValue: session.effort ?? "low", options: efforts.map(value => ({ value, name: value })),
      },
      {
        configId: "auto-summary", name: "Auto summary", type: "boolean", currentValue: session.autoSummary ?? false,
      },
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
let releaseHeldResume;
// Stored with the Sessions, because Codex keeps its rollouts across a restart.
const promptedSessions = new Set([...sessions].filter(([, session]) => session.prompted).map(([sessionId]) => sessionId));
// Keeps answering for the time Gnostic allows between SIGTERM and SIGKILL.
if (process.env.GNOSTIC_ACP_FIXTURE_IGNORE_TERM === "1") process.on("SIGTERM", () => {});
let rejectNextPrompt = process.env.GNOSTIC_ACP_FIXTURE_REJECT_FIRST_PROMPT === "1";

// Delays each "set", "close", "resume" or later "new" request named by GNOSTIC_ACP_FIXTURE_SLOW_REQUEST, after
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

// Record the endpoint before a possible refusal, without the bearer header.
function recordGateway(params) {
  const file = process.env.GNOSTIC_ACP_FIXTURE_GATEWAY_URLS;
  if (file) appendFileSync(file, `${params.mcpServers[0].url}\n`);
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
  .onRequest(acp.methods.agent.session.new, async ({ params, client }) => {
    const refuse = process.env.GNOSTIC_ACP_FIXTURE_REFUSE_NEW_FILE;
    if (refuse && existsSync(refuse)) throw new Error("Fixture refuses Session setup");
    if (sessions.size > 0) await delayRequest("new", "");
    recordGateway(params);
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
    const history = Number(process.env.GNOSTIC_ACP_FIXTURE_HISTORY_AFTER_LATER_SESSION ?? 0);
    if (history && sessions.size > 1) {
      // Many updates soon after the answer, while Gnostic records the new Session. The last one is for the first Session.
      const notify = (id, state) => client.notify(acp.methods.client.session.update, {
        sessionId: id, update: { sessionUpdate: "state_update", state },
      });
      const [firstSession] = sessions.keys();
      setTimeout(async () => {
        for (let sent = 0; sent < history; sent += 1) await notify(sessionId, "running");
        await notify(firstSession, "requires_action");
      }, 250);
    }
    const trigger = process.env.GNOSTIC_ACP_FIXTURE_CONFIG_TRIGGER;
    if (configurable && trigger) {
      // A Runtime-initiated change, independent of any prompt or set response.
      const timer = setInterval(async () => {
        if (!existsSync(trigger)) return;
        clearInterval(timer);
        session.model = "deep";
        session.effort = "high";
        await saveSessions();
        await client.notify(acp.methods.client.session.update, {
          sessionId, update: { sessionUpdate: "config_option_update", ...sessionConfig(session) },
        });
      }, 10);
      timer.unref();
    }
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
  .onRequest(acp.methods.agent.session.resume, async ({ params, client }) => {
    if (process.env.GNOSTIC_ACP_FIXTURE_RESUME_REQUEST_FILE) {
      await appendFile(process.env.GNOSTIC_ACP_FIXTURE_RESUME_REQUEST_FILE, `${JSON.stringify(params)}\n`);
    }
    recordGateway(params);
    if (process.env.GNOSTIC_ACP_FIXTURE_ASSERT_AMBIGUOUS_JOURNAL_FILE) {
      const journal = await readFile(process.env.GNOSTIC_ACP_FIXTURE_TIMELINE_JOURNAL_FILE, "utf8");
      const priorSessionRecord = journal.trim().split("\n").reverse()
        .find((record) => record.includes(JSON.stringify(params.sessionId)));
      const state = priorSessionRecord?.includes('"ambiguous"') ? "ambiguous" : "not-ambiguous";
      await writeFile(process.env.GNOSTIC_ACP_FIXTURE_ASSERT_AMBIGUOUS_JOURNAL_FILE, `${state}\n`);
    }
    // A held answer leaves when the next resume arrives, and ahead of that one's answer.
    if (releaseHeldResume) {
      await releaseHeldResume();
      releaseHeldResume = undefined;
      await new Promise((resolve) => setTimeout(resolve, 100));
    }
    // While this file exists, the fixture does not answer ("hang") or refuses.
    // "late-error" and "late-success" hold the answer until the next resume
    // arrives. "exit" stops the Runtime once.
    let answerHeld;
    const fault = process.env.GNOSTIC_ACP_FIXTURE_RESUME_FAULT_FILE;
    if (fault && existsSync(fault)) {
      const kind = await readFile(fault, "utf8");
      if (kind === "hang") await new Promise(() => {});
      if (kind === "exit") {
        await unlink(fault);
        process.exit(19);
      }
      if (kind.startsWith("late-")) {
        let answered;
        const done = new Promise((resolve) => { answered = resolve; });
        await new Promise((release) => { releaseHeldResume = () => { release(); return done; }; });
        answerHeld = () => {
          recordWire(`held_resume ${kind}`);
          answered();
        };
      }
      if (kind !== "late-success") {
        answerHeld?.();
        throw new Error("fixture is signed out");
      }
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
    // Like some Runtimes, report no options when the resumed Session is active already.
    const omitsOptions = process.env.GNOSTIC_ACP_FIXTURE_RESUME_OMITS_OPTIONS === "1"
      && activeSessions.has(params.sessionId);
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
    answerHeld?.();
    return omitsOptions ? {} : sessionConfig(session);
  })
  .onRequest(acp.methods.agent.session.close, async ({ params }) => {
    // Like codex-acp, the fixture forgets the active Session even if the close then fails.
    activeSessions.delete(params.sessionId);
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
    // The Turn of the last dispatch record that is on disk when the prompt arrives.
    // A journal that cannot be read must not hide the prompt.
    if (process.env.GNOSTIC_ACP_FIXTURE_DISPATCH_JOURNAL_FILE) {
      let dispatched;
      try {
        const journal = readFileSync(process.env.GNOSTIC_ACP_FIXTURE_DISPATCH_JOURNAL_FILE, "utf8");
        dispatched = [...journal.matchAll(/"dispatchedTurnID":"([^"]*)"/g)].at(-1)?.[1] ?? "none";
      } catch {
        dispatched = "unreadable";
      }
      recordWire(`dispatch_record ${dispatched}`);
    }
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
        ["The workspace is not known to this runtime.", "gateway-workspace-unknown"],
        ["The Workspace's folder changed since it was attached. Attach the Workspace again.", "gateway-workspace-binding-changed"],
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
        const result = await mcp(
          3,
          "tools/call",
          {
            name: invocationTool.name,
            arguments: JSON.parse(process.env.GNOSTIC_ACP_FIXTURE_WORKSPACE_TOOL_ARGUMENTS ?? '{"query":"fixture"}'),
          },
          expectsRejection,
        );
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
    // With `[fixture:refuse-after-progress]` the Runtime reports progress and then refuses the
    // prompt, so the update precedes an insertion that never happens.
    if (promptText.includes("[fixture:refuse-after-progress]")) {
      await client.notify(acp.methods.client.session.update, {
        sessionId: params.sessionId,
        update: {
          sessionUpdate: "agent_message_chunk",
          messageId: "progress-before-refusal",
          content: { type: "text", text: "progress before refusal" },
        },
      });
      throw acp.RequestError.invalidParams({ details: "fixture refusal" }, "Fixture refuses the prompt");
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
      // `permission-remembered` asks again unless the first answer was `allow-always`.
      const remembered = prompt.includes("[fixture:permission-remembered]");
      const fourOptions = [
        { optionId: "allow-always", name: "Always allow", kind: "allow_always" },
        { optionId: "allow-once", name: "Allow once", kind: "allow_once" },
        { optionId: "reject-always", name: "Always reject", kind: "reject_always" },
        { optionId: "reject-once", name: "Reject once", kind: "reject_once" },
      ];
      // 16 options that do not fit a live update: `permission-long-names` only with whole
      // names, `permission-long-ids` at any name length.
      const longOptions = /\[fixture:permission-long-(names|ids)\]/.exec(prompt);
      const asking = client.request(acp.methods.client.session.requestPermission, {
        sessionId: params.sessionId,
        title: commandPermission ? "echo fixture-private-command " + "Run ".repeat(100) : "Inspect fixture input",
        subject: prompt.includes("[fixture:permission-no-subject]") ? undefined : commandPermission ? {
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
          : remembered || prompt.includes("[fixture:permission-four]")
          ? fourOptions
          : longOptions
          ? Array.from({ length: 16 }, (_, index) => ({
              optionId: longOptions[1] === "ids" ? `option-${index}-${"i".repeat(100)}` : `option-${index}`,
              name: `Option ${index} ${"n".repeat(200)}`,
              kind: "allow_once",
            }))
          : prompt.includes("[fixture:permission-lasting]")
          ? [
              { optionId: "allow-always", name: "Always allow", kind: "allow_always" },
              { optionId: "reject-always", name: "Always reject", kind: "reject_always" },
            ]
          : prompt.includes("[fixture:permission-duplicate]")
          ? [
              { optionId: "same", name: "Allow once", kind: "allow_once" },
              { optionId: "same", name: "Reject once", kind: "reject_once" },
            ]
          : prompt.includes("[fixture:permission-empty]")
          ? []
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
      if (prompt.includes("[fixture:refuse-while-asking]")) {
        // Refuse the prompt only once the test says that the request reached the client.
        void asking.catch(() => {});
        const deadline = Date.now() + 10_000;
        while (!existsSync(process.env.GNOSTIC_ACP_FIXTURE_REFUSE_PROMPT_FILE) && Date.now() < deadline) {
          await new Promise(resolve => setTimeout(resolve, 10));
        }
        throw new Error("Fixture refused pending prompt");
      }
      const permission = await asking;
      if (process.env.GNOSTIC_ACP_FIXTURE_PERMISSION_RESULT_FILE) {
        await writeFile(process.env.GNOSTIC_ACP_FIXTURE_PERMISSION_RESULT_FILE, JSON.stringify(permission.outcome));
      }
      if (remembered) {
        const again = permission.outcome.optionId !== "allow-always";
        if (again) {
          await client.request(acp.methods.client.session.requestPermission, {
            sessionId: params.sessionId,
            title: "Inspect fixture input again",
            subject: {
              type: "tool_call",
              toolCall: { toolCallId: "fixture-permission-again", title: "Read", kind: "read", status: "pending" },
            },
            options: fourOptions,
          });
        }
        await writeFile(process.env.GNOSTIC_ACP_FIXTURE_PERMISSION_COUNT_FILE, again ? "2" : "1");
      }
      const outcome = prompt.includes("[fixture:permission-cancelled]")
        ? "cancelled"
        : process.env.GNOSTIC_ACP_FIXTURE_PERMISSION_OUTCOME ?? "selected:allow-once";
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
    const toolPatches = prompt.includes("[fixture:tool-kind-clear]")
      // The second patch clears the kind with `null` and moves the call to another file.
      ? [
        {
          toolCallId: "fixture-cleared-tool", title: "Change fixture file", kind: "delete", status: "pending",
          locations: [{ path: "/fixture/old.txt" }],
        },
        {
          toolCallId: "fixture-cleared-tool", kind: null, status: "completed",
          locations: [{ path: "/fixture/notes.txt", line: 3 }],
        },
      ]
      : prompt.includes("[fixture:tool-patch]")
      // The last patch names only a title. A patch keeps every field that it omits.
      ? [
        { toolCallId: "fixture-patch-tool", title: "Edit fixture file", status: "pending" },
        {
          toolCallId: "fixture-patch-tool", status: "completed", kind: "edit",
          locations: [{ path: "/fixture/notes.txt", line: 3 }],
        },
        { toolCallId: "fixture-patch-tool", title: "Edited fixture file" },
      ]
      : [
        {
          toolCallId: "fixture-tool-1", title: "Inspect fixture input", name: "fixture.inspect",
          kind: "read", status: "pending",
        },
        {
          toolCallId: "fixture-tool-1", status: "completed", title: "Inspect fixture input",
          rawOutput: { inspected: true },
        },
      ];
    for (const patch of toolPatches) {
      await client.notify(acp.methods.client.session.update, {
        sessionId: params.sessionId,
        update: { sessionUpdate: "tool_call_update", ...patch },
      });
    }

    const stopReason = prompt.includes("[fixture:max-tokens]") ? "max_tokens"
      : prompt.includes("[fixture:refusal]") ? "refusal"
      : prompt.includes("[fixture:max-turn-requests]") ? "max_turn_requests"
      : prompt.includes("[fixture:idle-error]") ? "error"
      : prompt.includes("[fixture:unknown-stop-reason]") ? "fixture_private_reason"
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
      throw acp.RequestError.invalidParams({ details: "unavailable choice" }, "Fixture rejected choice");
    }
    await saveSessions();
    await delayRequest("set", params.sessionId);
    // "1" for each change, or the ID of the one option whose changes are uncertain.
    const uncertain = process.env.GNOSTIC_ACP_FIXTURE_MALFORMED_CONFIG_RESPONSE;
    if (uncertain === "1" || uncertain === params.configId) {
      // Apply the change but omit the required response field to simulate an uncertain result.
      process.stdout.write(JSON.stringify({ jsonrpc: "2.0", id: requestId, result: {} }) + "\n");
      await new Promise(() => {});
    }
    const result = sessionConfig(session);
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
