"use strict";

/**
 * report-context, measured. IDE hooks record a chat's real context occupancy here, and
 * scripts/ticket/Set-TicketCtxPct.ps1 reads it when called without -Percent, so ledger
 * CtxS%/CtxR%/Ctx% stop being typed-in estimates. Names no IDE.
 *
 * File: scripts/.ctx-usage.json (gitignored), or TMO_CTX_USAGE_FILE (tests):
 *   { "latest": { session, pct, at, source }, "sessions": { "<id>": { ... } } }
 */

const fs = require("fs");
const path = require("path");
const { writeHookError } = require("./hook-log");

const DEFAULT_FILE = path.join(__dirname, "..", "..", "scripts", ".ctx-usage.json");
const TAIL_BYTES = 512 * 1024;

function usageFile() {
  return process.env.TMO_CTX_USAGE_FILE || DEFAULT_FILE;
}

function readUsage() {
  try {
    const data = JSON.parse(fs.readFileSync(usageFile(), "utf8"));
    if (!data.sessions) data.sessions = {};
    return data;
  } catch (error) {
    writeHookError("context-usage", error);
    return { latest: null, sessions: {} };
  }
}

/** The cost state last recorded for a session, so the next read starts where it stopped. */
function priorCost(session) {
  const entry = readUsage().sessions[String(session || "")];
  return (entry && entry.cost) || null;
}

/** Record one measurement, with the chat's running cost when given. Keeps the newest 20 sessions. */
function record(session, pct, source, cost) {
  if (!Number.isFinite(pct)) return null;
  const entry = {
    session: String(session || ""),
    pct: Math.max(0, Math.min(100, Math.round(pct))),
    at: new Date().toISOString(),
    source: source || "hook",
  };
  if (cost) entry.cost = cost;
  const file = usageFile();
  const data = readUsage();
  data.latest = entry;
  if (entry.session) data.sessions[entry.session] = entry;
  const ids = Object.keys(data.sessions).sort((a, b) => (data.sessions[a].at < data.sessions[b].at ? 1 : -1));
  for (const id of ids.slice(20)) delete data.sessions[id];
  fs.writeFileSync(file, JSON.stringify(data, null, 2) + "\n");
  return entry;
}

/**
 * Context occupancy from a transcript (JSON lines). Uses the last assistant message's
 * usage: input + cache creation + cache read tokens, the same sum a status line's
 * used_percentage reports, over the context window. The window is TMO_CONTEXT_WINDOW,
 * else 200k, else 1M once usage is past 200k.
 */
function fromTranscript(transcriptPath) {
  let text;
  try {
    const fd = fs.openSync(transcriptPath, "r");
    try {
      const size = fs.fstatSync(fd).size;
      const start = Math.max(0, size - TAIL_BYTES);
      const buf = Buffer.alloc(size - start);
      fs.readSync(fd, buf, 0, buf.length, start);
      text = buf.toString("utf8");
    } finally {
      fs.closeSync(fd);
    }
  } catch (error) {
    writeHookError("context-usage", error);
    return null;
  }
  const lines = text.split(/\r?\n/);
  for (let i = lines.length - 1; i >= 0; i--) {
    const line = lines[i];
    if (!line.includes('"usage"') && !line.includes('"input_tokens"')) continue;
    let row;
    try {
      row = JSON.parse(line);
    } catch (error) {
      // A tail read starts mid-line. Only a whole object that fails to parse is a hook failure.
      if (line.trimStart().startsWith("{")) writeHookError("context-usage", error);
      continue;
    }
    const usage = row && row.message && row.message.usage;
    let used = 0;
    if (usage && !row.isSidechain) {
      used =
        Number(usage.input_tokens || 0) +
        Number(usage.cache_creation_input_tokens || 0) +
        Number(usage.cache_read_input_tokens || 0);
    } else if (row && (row.input_tokens !== undefined || row.cache_read_tokens !== undefined)) {
      if (row.type === "PLANNER_RESPONSE" || row.source === "MODEL") {
        used =
          Number(row.input_tokens || 0) +
          Number(row.cache_creation_input_tokens || 0) +
          Number(row.cache_read_tokens || 0);
      }
    }
    if (!used) continue;
    const configured = Number(process.env.TMO_CONTEXT_WINDOW);
    const window = configured > 0 ? configured : used > 200000 ? 1000000 : 200000;
    return (used / window) * 100;
  }
  return null;
}

/**
 * Context occupancy from a Codex PostModelRequest token_usage object. Codex input_tokens
 * is the reported prompt total; cached_input_tokens is a subset and is not added again.
 * Codex does not report the context window in this event, so use TMO_CONTEXT_WINDOW or
 * the same heuristic as fromTranscript. A reported zero is a real 0% measurement; missing
 * or invalid usage is unknown and returns null.
 */
function fromTokenUsage(usage) {
  if (!usage || typeof usage !== "object" || Array.isArray(usage)) return null;
  const used = usage.input_tokens;
  if (typeof used !== "number" || !Number.isFinite(used) || used < 0) return null;
  const configured = Number(process.env.TMO_CONTEXT_WINDOW);
  const window = configured > 0 ? configured : used > 200000 ? 1000000 : 200000;
  return (used / window) * 100;
}

const PRICES_FILE = path.join(__dirname, "model-prices.json");
let prices = null;
function priceFor(model) {
  if (!prices) {
    try {
      prices = JSON.parse(fs.readFileSync(PRICES_FILE, "utf8"));
    } catch (error) {
      writeHookError("context-usage", error);
      prices = {};
    }
  }
  return model && !model.startsWith("_") ? prices[model] || null : null;
}

/** The main transcript plus its subagent transcripts (<session>/subagents/*.jsonl). */
function transcriptFiles(transcriptPath) {
  const files = [transcriptPath];
  const dir = path.join(transcriptPath.replace(/\.jsonl$/i, ""), "subagents");
  try {
    for (const f of fs.readdirSync(dir).sort()) if (f.endsWith(".jsonl")) files.push(path.join(dir, f));
  } catch {
    // no subagents yet
  }
  return files;
}

/** Whole lines appended since offset, and the offset after the last one. */
function readSince(file, offset) {
  let fd;
  try {
    fd = fs.openSync(file, "r");
    const size = fs.fstatSync(fd).size;
    if (size <= offset) return null;
    const buf = Buffer.alloc(size - offset);
    fs.readSync(fd, buf, 0, buf.length, offset);
    const cut = buf.lastIndexOf(0x0a);
    if (cut < 0) return null;
    return { text: buf.subarray(0, cut).toString("utf8"), end: offset + cut + 1 };
  } catch (error) {
    writeHookError("context-usage", error);
    return null;
  } finally {
    if (fd !== undefined) fs.closeSync(fd);
  }
}

const FIELDS = ["input", "cacheWrite", "cacheRead", "output"];

function bump(byModel, model, u, sign) {
  const m = byModel[model] || (byModel[model] = { input: 0, cacheWrite: 0, cacheRead: 0, output: 0 });
  for (const k of FIELDS) m[k] += sign * u[k];
}

/**
 * The chat's running cost: every assistant usage in the transcript and its subagents, read
 * incrementally from where `prior` stopped. Claude Code writes one line per content block
 * with the same message id; a repeated id replaces the previous line's usage instead of
 * adding to it. usd prices each model from model-prices.json (API rates, an estimate);
 * a model with no price counts in tokens and is listed in unpriced.
 */
function costFromTranscript(transcriptPath, prior) {
  const state = JSON.parse(JSON.stringify(prior || {}));
  state.files = state.files || {};
  state.last = state.last || {};
  state.byModel = state.byModel || {};
  for (const file of transcriptFiles(transcriptPath)) {
    const chunk = readSince(file, state.files[file] || 0);
    if (!chunk) continue;
    for (const line of chunk.text.split("\n")) {
      if (!line.includes('"usage"')) continue;
      let row;
      try {
        row = JSON.parse(line);
      } catch {
        continue;
      }
      const msg = row && row.message;
      const usage = msg && msg.usage;
      const model = String((msg && msg.model) || "").replace(/\[.*$/, "");
      if (!usage || !model || model.startsWith("<")) continue;
      const u = {
        input: Number(usage.input_tokens || 0),
        cacheWrite: Number(usage.cache_creation_input_tokens || 0),
        cacheRead: Number(usage.cache_read_input_tokens || 0),
        output: Number(usage.output_tokens || 0),
      };
      const prev = state.last[file];
      if (msg.id && prev && prev.id === msg.id) bump(state.byModel, prev.model, prev.u, -1);
      bump(state.byModel, model, u, 1);
      state.last[file] = msg.id ? { id: msg.id, model, u } : null;
    }
    state.files[file] = chunk.end;
  }
  let tokens = 0;
  let usd = 0;
  let priced = false;
  const unpriced = [];
  for (const [model, m] of Object.entries(state.byModel)) {
    tokens += FIELDS.reduce((s, k) => s + m[k], 0);
    const p = priceFor(model);
    if (!p) {
      unpriced.push(model);
      continue;
    }
    priced = true;
    usd += (m.input * p.input + m.cacheWrite * p.cacheWrite + m.cacheRead * p.cacheRead + m.output * p.output) / 1e6;
  }
  if (!tokens) return null;
  return Object.assign(state, { usd: priced ? Math.round(usd * 10000) / 10000 : null, tokens, unpriced });
}

module.exports = { record, fromTranscript, fromTokenUsage, usageFile, priorCost, costFromTranscript };
