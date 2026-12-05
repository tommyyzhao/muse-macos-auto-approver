#!/usr/bin/env node
// muse-bridge v2: an ACP v1 agent that relays T3 Code prompts to Muse
// side chats via a file-based turn protocol, hardened for production.
// Version 0.3.0.
//
// Protocol: newline-delimited JSON-RPC over stdio (ACP). stdout is the
// protocol channel ONLY — all diagnostics go to bridge/bridge.log (JSONL).
//
// File protocol (all under the bridge dir):
//   inbox/<turnId>.json      bridge -> dispatcher: a queued turn
//                            {turnId, sessionId, threadId, cwd, text,
//                             request, receivedAt} — `request` is the
//                             clean <user_request> body; `text` is the
//                             raw prompt text, kept for compatibility.
//   inbox/done/<turnId>.json bridge: a finished turn's inbox file, moved
//                            here by the bridge when the turn ends
//                            (answered, cancelled, or timeout). The
//                            dispatcher drains inbox/*.json only.
//   outbox/<turnId>.json     dispatcher -> bridge: the final reply {text}
//   progress/<turnId>.json   dispatcher -> bridge: interim status {text, at};
//                            each new version is emitted as an
//                            agent_message_chunk WITHOUT ending the turn
//   cancelled/<turnId>.json  bridge -> dispatcher: turn was cancelled in T3;
//                            dispatcher must skip/stop it
//   claims/<turnId>.lock     dispatcher: per-turn claim lock (dispatcher-owned)
//   threads.json             durable session mapping (see below)
//   bridge.log               structured JSONL log (rotated at 5 MB on startup)
//
// threads.json shape:
//   { "bySession": { "<sessionId>": {sessionId, threadId, sideChatId, cwd,
//                                    state, createdAt, updatedAt, turns} },
//     "byThread":  { "<threadId>": "<sessionId>" } }
// The bridge owns session fields; the dispatcher fills sideChatId/threadId.
// ALL writers must take the lock file threads.json.lock and write
// atomically (tmp + rename), preserving fields they do not own.
//
// Restart continuity: the bridge advertises loadSession + session resume and
// restores sessions from threads.json, so a T3 thread keeps the same ACP
// sessionId (and therefore the same side chat) across bridge/server
// restarts. T3 never passes its thread id to an ACP process (session/new
// carries only cwd/mcpServers), so threadId is correlated by the
// dispatcher via the t3 CLI and recorded when known; sessionId is the
// durable key (it is the thread's nativeThreadRef in T3's own DB).
//
// Env overrides (used by standalone tests):
//   MUSE_BRIDGE_DIR        bridge dir (default: this file's directory)
//   MUSE_BRIDGE_TIMEOUT_MS turn timeout (default 60 min)
//   MUSE_BRIDGE_POLL_MS    outbox poll interval (default 1000)
//   MUSE_BRIDGE_ORPHAN_MS  orphan scan interval (default 60000)
import { createInterface } from "node:readline";
import {
  appendFileSync,
  existsSync,
  mkdirSync,
  readFileSync,
  renameSync,
  statSync,
  unlinkSync,
  writeFileSync,
  readdirSync,
} from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { randomUUID } from "node:crypto";

const BASE = process.env.MUSE_BRIDGE_DIR || dirname(fileURLToPath(import.meta.url));
const INBOX = join(BASE, "inbox");
const INBOX_DONE = join(INBOX, "done");
const OUTBOX = join(BASE, "outbox");
const CANCELLED = join(BASE, "cancelled");
const PROGRESS = join(BASE, "progress");
const CLAIMS = join(BASE, "claims");
const ORPHANED = join(OUTBOX, "orphaned");
const THREADS_PATH = join(BASE, "threads.json");
const THREADS_LOCK = join(BASE, "threads.json.lock");
const LOG = join(BASE, "bridge.log");
for (const d of [INBOX, INBOX_DONE, OUTBOX, CANCELLED, PROGRESS, CLAIMS, ORPHANED])
  mkdirSync(d, { recursive: true, mode: 0o700 });

// Rotate bridge.log at 5 MB on startup (bridge.log -> bridge.log.1).
try {
  if (existsSync(LOG) && statSync(LOG).size > 5 * 1024 * 1024) renameSync(LOG, `${LOG}.1`);
} catch {}

const POLL_MS = Number(process.env.MUSE_BRIDGE_POLL_MS || 1000);
const TIMEOUT_MS = Number(process.env.MUSE_BRIDGE_TIMEOUT_MS || 60 * 60 * 1000);
const ORPHAN_MS = Number(process.env.MUSE_BRIDGE_ORPHAN_MS || 60000);
const TIMEOUT_MIN = Math.round(TIMEOUT_MS / 60000) || 1;

function log(event, data = {}) {
  try {
    appendFileSync(LOG, JSON.stringify({ t: new Date().toISOString(), event, ...data }) + "\n");
  } catch {}
}
function send(obj) {
  process.stdout.write(JSON.stringify(obj) + "\n");
}
function reply(id, result) {
  send({ jsonrpc: "2.0", id, result });
}
function replyError(id, code, message) {
  send({ jsonrpc: "2.0", id, error: { code, message } });
}
function notify(method, params) {
  send({ jsonrpc: "2.0", method, params });
}
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// ---------- threads.json: locked, atomic, field-preserving ----------
function readThreads() {
  try {
    const parsed = JSON.parse(readFileSync(THREADS_PATH, "utf8"));
    if (parsed && typeof parsed === "object" && parsed.bySession) return parsed;
  } catch {}
  return { bySession: {}, byThread: {} };
}
async function withThreadsLock(fn) {
  const deadline = Date.now() + 15000;
  for (;;) {
    try {
      writeFileSync(THREADS_LOCK, String(process.pid), { flag: "wx" });
      break;
    } catch {
      // Break a stale lock (holder pid gone or lock older than 5s).
      try {
        const st = statSync(THREADS_LOCK);
        if (Date.now() - st.mtimeMs > 5000) unlinkSync(THREADS_LOCK);
      } catch {}
      if (Date.now() > deadline) throw new Error("threads.json lock timeout");
      await sleep(100);
    }
  }
  try {
    return fn();
  } finally {
    try {
      unlinkSync(THREADS_LOCK);
    } catch {}
  }
}
function writeThreadsAtomic(data) {
  const tmp = `${THREADS_PATH}.tmp-${process.pid}-${randomUUID()}`;
  writeFileSync(tmp, JSON.stringify(data, null, 2), { mode: 0o600 });
  renameSync(tmp, THREADS_PATH);
}
// Mutate one session record, preserving fields owned by the dispatcher
// (sideChatId, threadId) unless the patch explicitly sets them.
async function patchSession(sessionId, patch) {
  return withThreadsLock(() => {
    const data = readThreads();
    const cur = data.bySession[sessionId] || { sessionId, createdAt: new Date().toISOString(), turns: 0 };
    const next = { ...cur, ...patch, sessionId, updatedAt: new Date().toISOString() };
    data.bySession[sessionId] = next;
    if (next.threadId) data.byThread[next.threadId] = sessionId;
    writeThreadsAtomic(data);
    return next;
  });
}
function getSessionRecord(sessionId) {
  return readThreads().bySession[sessionId] || null;
}

// ---------- generic file helpers ----------
function writeJsonAtomic(path, obj) {
  const tmp = `${path}.tmp-${process.pid}-${randomUUID()}`;
  writeFileSync(tmp, JSON.stringify(obj, null, 2), { mode: 0o600 });
  renameSync(tmp, path);
}
function readJsonSafe(path) {
  try {
    return JSON.parse(readFileSync(path, "utf8"));
  } catch {
    return null;
  }
}

// ---------- sessions (in-memory view; threads.json is the durable copy) ----------
const sessions = new Map(); // sessionId -> { cwd, activeTurnId, cancelledTurns:Set }
const finishedTurns = new Map(); // turnId -> outcome, for orphan detection

function modelBlock() {
  return {
    models: {
      availableModels: [
        {
          modelId: "muse-side-chat",
          name: "Muse Spark (side chat)",
          description: "Relayed to a Muse side chat by the T3 dispatcher",
        },
      ],
      currentModelId: "muse-side-chat",
    },
    modes: {
      availableModes: [{ id: "default", name: "Default", description: "Relay to Muse side chat" }],
      currentModeId: "default",
    },
  };
}

async function ensureSession(sessionId, cwd) {
  let s = sessions.get(sessionId);
  if (!s) {
    s = { cwd: cwd ?? null, activeTurnId: null, cancelledTurns: new Set() };
    sessions.set(sessionId, s);
  }
  if (cwd) s.cwd = cwd;
  return s;
}

function extractText(promptBlocks) {
  const parts = [];
  for (const block of promptBlocks ?? []) {
    if (!block || typeof block !== "object") continue;
    if (block.type === "text" && typeof block.text === "string") parts.push(block.text);
    else if (block.type === "resource_link" && block.uri) parts.push(`[resource: ${block.uri}]`);
    else if (block.type === "resource" && block.resource?.text) parts.push(block.resource.text);
  }
  return parts.join("\n");
}

// Clean <user_request> body out of the raw T3 prompt text. If the tag is
// present, take the innermost/last block (last <user_request> ... first
// </user_request> after it); otherwise use the whole text. Either way,
// strip T3's wrapper blocks and any leading "[T3 Code: ...]" marker line.
//
// Caveat: the request body itself may quote `<user_request>` literally
// (e.g. `<user_request>...</user_request>` mentioned in task text). That
// makes the "last" block degenerate ("..."), so a tiny innermost body
// falls back to the outermost block (first open ... last close), which is
// the real request.
function extractUserRequest(rawText) {
  let body = rawText ?? "";
  const firstOpen = body.indexOf("<user_request>");
  if (firstOpen !== -1) {
    const lastOpen = body.lastIndexOf("<user_request>");
    const innerClose = body.indexOf("</user_request>", lastOpen);
    const lastClose = body.lastIndexOf("</user_request>");
    let inner = null;
    if (innerClose !== -1) inner = body.slice(lastOpen + "<user_request>".length, innerClose);
    if (inner !== null && inner.trim().length >= 10) body = inner;
    else if (lastClose !== -1 && lastClose > firstOpen)
      body = body.slice(firstOpen + "<user_request>".length, lastClose);
  }
  body = body
    .replace(/<t3_code_instructions>[\s\S]*?<\/t3_code_instructions>/g, "")
    .replace(/<runtime_info>[\s\S]*?<\/runtime_info>/g, "")
    .trim();
  const lines = body.split("\n");
  if (lines.length && lines[0].trimStart().startsWith("[T3 Code:")) lines.shift();
  return lines.join("\n").trim();
}

function emitChunk(sessionId, text) {
  const chunks = [];
  for (let i = 0; i < text.length; i += 800) chunks.push(text.slice(i, i + 800));
  if (chunks.length === 0) chunks.push("");
  for (const chunk of chunks) {
    notify("session/update", {
      sessionId,
      update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: chunk } },
    });
  }
}

async function handlePrompt(id, params) {
  const sessionId = params?.sessionId;
  const session = sessions.get(sessionId);
  if (!session) return replyError(id, -32602, `unknown session ${sessionId}`);
  // Never clobber an in-flight turn: T3 must not overlap prompts on one
  // session, and silently overwriting activeTurnId would strand the first
  // turn (its cancel/outbox would be attributed to the wrong turn).
  if (session.activeTurnId) {
    log("prompt.busy", { sessionId, activeTurnId: session.activeTurnId });
    return replyError(
      id,
      -32602,
      `session ${sessionId} already has an active turn ${session.activeTurnId}`,
    );
  }
  const record = getSessionRecord(sessionId);
  const turnNo = (record?.turns || 0) + 1;
  const turnId = `${sessionId}__${turnNo}__${Date.now()}`;
  const text = extractText(params?.prompt);
  const receivedAt = new Date().toISOString();
  // Lazy session persistence: session/new writes nothing to threads.json;
  // the record is created here, on the first real turn (with cwd).
  await patchSession(sessionId, { turns: turnNo, state: "active", cwd: session.cwd ?? null });
  writeJsonAtomic(join(INBOX, `${turnId}.json`), {
    turnId,
    sessionId,
    threadId: record?.threadId ?? null,
    cwd: session.cwd ?? null,
    text,
    request: extractUserRequest(text),
    receivedAt,
  });
  session.activeTurnId = turnId;
  log("prompt.queued", { turnId, sessionId, threadId: record?.threadId ?? null, chars: text.length });

  const outPath = join(OUTBOX, `${turnId}.json`);
  const progPath = join(PROGRESS, `${turnId}.json`);
  const deadline = Date.now() + TIMEOUT_MS;
  let replyText = null;
  let outcome = null;
  let lastProgress = null;
  let emittedProgress = false;
  while (Date.now() < deadline) {
    if (session.cancelledTurns.has(turnId)) {
      outcome = "cancelled";
      break;
    }
    // Interim progress: emit each new version once, never end the turn.
    const prog = readJsonSafe(progPath);
    if (prog && typeof prog.text === "string" && prog.text) {
      const stamp = prog.at || prog.text;
      if (stamp !== lastProgress) {
        lastProgress = stamp;
        emittedProgress = true;
        emitChunk(sessionId, prog.text.trimEnd() + "\n\n");
        log("prompt.progress", { turnId, chars: prog.text.length });
      }
    }
    if (existsSync(outPath)) {
      const parsed = readJsonSafe(outPath);
      if (parsed && typeof parsed.text === "string") {
        replyText = parsed.text;
        outcome = "answered";
        // Consume the reply file so the orphan scan does not later
        // misclassify this delivered reply as a late/orphan one.
        try {
          unlinkSync(outPath);
        } catch {}
        break;
      }
      // Unparseable = mid-write by a non-atomic writer; keep polling.
    }
    await sleep(POLL_MS);
  }
  if (outcome === null) outcome = "timeout";
  session.activeTurnId = null;
  session.cancelledTurns.delete(turnId); // per-turn flag: never latches
  finishedTurns.set(turnId, outcome);
  if (finishedTurns.size > 500) finishedTurns.delete(finishedTurns.keys().next().value);

  // Bridge owns inbox lifecycle: a finished turn's inbox file moves to
  // inbox/done/ and its progress + claim files are removed, so the
  // dispatcher never re-drains it.
  try {
    renameSync(join(INBOX, `${turnId}.json`), join(INBOX_DONE, `${turnId}.json`));
  } catch (err) {
    if (err?.code !== "ENOENT") log("prompt.done_move_error", { turnId, error: String(err) });
  }
  for (const p of [progPath, join(CLAIMS, `${turnId}.lock`)]) {
    try {
      unlinkSync(p);
    } catch {}
  }

  if (outcome === "cancelled") {
    log("prompt.cancelled", { turnId });
    return reply(id, { stopReason: "cancelled" });
  }
  if (outcome === "timeout") {
    log("prompt.timeout", { turnId });
    emitChunk(
      sessionId,
      `[muse-bridge system notice] No reply arrived from the Muse side chat within ${TIMEOUT_MIN} minutes, so this turn was closed by the bridge. This notice is from the bridge software, not from Muse. The request's inbox file moves to inbox/done/; if a reply arrives late it is logged as an orphan and is not delivered here.`,
    );
    return reply(id, { stopReason: "end_turn" });
  }
  log("prompt.answered", { turnId, chars: replyText.length });
  // Keep the final reply cleanly separated from any progress chunk: the
  // progress chunk already ends with a blank line, so one leading newline
  // here guarantees separation even if that changes.
  let finalText = replyText;
  if (emittedProgress && !finalText.startsWith("\n")) finalText = "\n" + finalText;
  emitChunk(sessionId, finalText);
  return reply(id, { stopReason: "end_turn" });
}

// Orphan scan: an outbox file for a turn that already finished (timeout or
// cancel) is a late reply — log it and move it aside, never deliver it.
// finishedTurns is in-memory only, so a turn that finished before a bridge
// restart is detected via its durable markers instead: its inbox file
// moved to inbox/done/, or a cancelled/<turnId>.json marker exists.
function scanOrphans() {
  try {
    for (const name of readdirSync(OUTBOX)) {
      if (!name.endsWith(".json")) continue;
      const turnId = name.slice(0, -5);
      const isCancelled = existsSync(join(CANCELLED, name));
      const isDone = existsSync(join(INBOX_DONE, name));
      if (finishedTurns.has(turnId) || isDone || isCancelled) {
        renameSync(join(OUTBOX, name), join(ORPHANED, name));
        log("orphan.reply", {
          turnId,
          outcome: finishedTurns.get(turnId) ?? (isCancelled ? "cancelled" : "done"),
        });
      }
    }
  } catch (err) {
    log("orphan.scan_error", { error: String(err) });
  }
}
setInterval(scanOrphans, ORPHAN_MS).unref();

async function handle(msg) {
  const { id, method, params } = msg;
  const isRequest = id !== undefined && id !== null;
  log("rpc.in", { method, id: id ?? null });
  try {
    switch (method) {
      case "initialize":
        // ACP v1 response shape (no top-level "info" key: that is how T3's
        // effect-acp client detects generation 1 and switches to v1 methods).
        return reply(id, {
          protocolVersion: 1,
          agentCapabilities: {
            loadSession: true,
            promptCapabilities: { image: false, audio: false, embeddedContext: false },
            sessionCapabilities: { resume: {} },
          },
          authMethods: [],
          agentInfo: { name: "muse-bridge", title: "Muse (side chat bridge)", version: "0.3.0" },
        });
      case "authenticate":
        return reply(id, {});
      case "session/new": {
        const sessionId = `muse-${randomUUID()}`;
        await ensureSession(sessionId, params?.cwd ?? null);
        // No threads.json write here: the record is persisted lazily by
        // handlePrompt on the first real turn, so session/new probes never
        // pollute threads.json with turns === 0 records.
        log("session.new", { sessionId, cwd: params?.cwd ?? null });
        return reply(id, { sessionId, ...modelBlock() });
      }
      case "session/load":
      case "session/resume": {
        const sessionId = params?.sessionId;
        if (!sessionId) return replyError(id, -32602, "missing sessionId");
        await ensureSession(sessionId, params?.cwd ?? null);
        const rec = getSessionRecord(sessionId);
        if (!rec) await patchSession(sessionId, { cwd: params?.cwd ?? null, state: "active" });
        else await patchSession(sessionId, { state: "active" });
        log(method === "session/load" ? "session.load" : "session.resume", {
          sessionId,
          known: !!rec,
          sideChatId: rec?.sideChatId ?? null,
        });
        // No history replay: the conversation lives in the Muse side chat
        // and T3 keeps its own transcript. Restoring the sessionId binding
        // is what matters.
        return reply(id, { ...modelBlock() });
      }
      case "session/prompt":
        return await handlePrompt(id, params);
      case "session/cancel": {
        const session = sessions.get(params?.sessionId);
        const turnId = session?.activeTurnId ?? null;
        if (session && turnId) {
          session.cancelledTurns.add(turnId);
          // Marker file so the dispatcher skips/stops this turn even if it
          // has not claimed it yet.
          writeJsonAtomic(join(CANCELLED, `${turnId}.json`), {
            turnId,
            sessionId: params?.sessionId,
            cancelledAt: new Date().toISOString(),
          });
          log("session.cancel", { sessionId: params?.sessionId ?? null, turnId });
        } else if (params?.sessionId) {
          // No active turn in memory (e.g. after a bridge restart, when
          // sessions are not yet reloaded): cancel any queued turn file
          // for this session too, so the dispatcher skips it.
          let found = false;
          try {
            for (const name of readdirSync(INBOX)) {
              if (!name.startsWith(`${params.sessionId}__`) || !name.endsWith(".json")) continue;
              found = true;
              const tid = name.slice(0, -5);
              writeJsonAtomic(join(CANCELLED, `${tid}.json`), {
                turnId: tid,
                sessionId: params.sessionId,
                cancelledAt: new Date().toISOString(),
              });
              log("session.cancel.queued", { sessionId: params.sessionId, turnId: tid });
            }
          } catch {}
          if (!found) log("session.cancel.noop", { sessionId: params.sessionId ?? null });
        } else {
          log("session.cancel.noop", { sessionId: params?.sessionId ?? null });
        }
        if (isRequest) return reply(id, {});
        return;
      }
      case "session/set_model":
      case "session/set_mode":
      case "session/set_config_option":
        if (isRequest) return reply(id, {});
        return;
      case "session/close": {
        const sessionId = params?.sessionId;
        sessions.delete(sessionId);
        if (sessionId) await patchSession(sessionId, { state: "closed" });
        log("session.close", { sessionId: sessionId ?? null });
        if (isRequest) return reply(id, {});
        return;
      }
      default:
        log("rpc.unhandled", { method });
        if (isRequest) return replyError(id, -32601, `method not found: ${method}`);
        return;
    }
  } catch (err) {
    log("rpc.error", { method, error: String(err) });
    if (isRequest) replyError(id, -32603, String(err));
  }
}

const rl = createInterface({ input: process.stdin, crlfDelay: Infinity });
rl.on("line", (line) => {
  const trimmed = line.trim();
  if (!trimmed) return;
  let msg;
  try {
    msg = JSON.parse(trimmed);
  } catch {
    log("rpc.badjson", { line: trimmed.slice(0, 200) });
    return;
  }
  // Do not await: prompts are long-running; other messages (cancel) must flow.
  void handle(msg);
});
process.stdin.on("end", () => process.exit(0));
log("agent.start", { pid: process.pid, version: "0.3.0", timeoutMs: TIMEOUT_MS });
