#!/usr/bin/env node
"use strict";

/**
 * Tests for hooks/core/context-usage.js and the Claude Stop hook that feeds it.
 * Run: node hooks/tests/context-usage.test.js
 */
const assert = require("assert");
const { spawnSync } = require("child_process");
const fs = require("fs");
const os = require("os");
const path = require("path");

const TMP = fs.mkdtempSync(path.join(os.tmpdir(), "ctx-usage-"));
process.env.TMO_CTX_USAGE_FILE = path.join(TMP, "usage.json");
delete process.env.TMO_CONTEXT_WINDOW;
const { record, fromTranscript, fromTokenUsage, costFromTranscript } = require("../core/context-usage.js");
const STOP_HOOK = path.join(__dirname, "..", "..", "adapters", "claude", "hooks", "context-usage.js");

function transcript(name, rows) {
  const p = path.join(TMP, name);
  fs.writeFileSync(p, rows.map((r) => JSON.stringify(r)).join("\n") + "\n");
  return p;
}

const assistant = (input, cacheCreate, cacheRead, extra) =>
  Object.assign(
    {
      type: "assistant",
      message: {
        role: "assistant",
        model: "claude-opus-5-5",
        usage: { input_tokens: input, cache_creation_input_tokens: cacheCreate, cache_read_input_tokens: cacheRead, output_tokens: 500 },
      },
    },
    extra || {}
  );

let passed = 0;
let failed = 0;
function test(name, fn) {
  try {
    fn();
    console.log("  ✓ " + name);
    passed++;
  } catch (err) {
    console.error("  ✗ " + name);
    console.error("    " + err.message);
    failed++;
  }
}

console.log("context-usage tests");

test("reads the last main-chain assistant usage over a 200k window", () => {
  const p = transcript("a.jsonl", [
    assistant(10, 0, 1000),
    { type: "user", message: { role: "user", content: "hi" } },
    assistant(2000, 8000, 90000),
    assistant(50, 0, 150000, { isSidechain: true }),
  ]);
  assert.strictEqual(Math.round(fromTranscript(p)), 50);
});

test("switches to a 1M window once usage passes 200k", () => {
  const p = transcript("b.jsonl", [assistant(0, 0, 300000)]);
  assert.strictEqual(Math.round(fromTranscript(p)), 30);
});

test("returns null for a missing transcript or one with no usage", () => {
  assert.strictEqual(fromTranscript(path.join(TMP, "nope.jsonl")), null);
  assert.strictEqual(fromTranscript(transcript("c.jsonl", [{ type: "user" }])), null);
});

test("normalizes Codex input token usage without double-counting cached tokens", () => {
  assert.strictEqual(fromTokenUsage({ input_tokens: 100000, cached_input_tokens: 90000 }), 50);
  assert.strictEqual(fromTokenUsage({ input_tokens: 300000, cached_input_tokens: 100000 }), 30);
});

test("uses configured Codex context window and accepts measured zero input", () => {
  process.env.TMO_CONTEXT_WINDOW = "400000";
  assert.strictEqual(fromTokenUsage({ input_tokens: 100000 }), 25);
  assert.strictEqual(fromTokenUsage({ input_tokens: 0 }), 0);
  delete process.env.TMO_CONTEXT_WINDOW;
});

test("returns null for absent or invalid Codex token usage", () => {
  assert.strictEqual(fromTokenUsage(null), null);
  assert.strictEqual(fromTokenUsage({}), null);
  assert.strictEqual(fromTokenUsage({ input_tokens: -1 }), null);
  assert.strictEqual(fromTokenUsage({ input_tokens: "100" }), null);
});

test("record keeps latest and per-session entries", () => {
  record("s1", 41.6, "test");
  record("s2", 12, "test");
  const data = JSON.parse(fs.readFileSync(process.env.TMO_CTX_USAGE_FILE, "utf8"));
  assert.strictEqual(data.latest.session, "s2");
  assert.strictEqual(data.sessions.s1.pct, 42);
});

test("the Claude Stop hook records the session's measured value silently", () => {
  const p = transcript("d.jsonl", [assistant(0, 0, 60000)]);
  const r = spawnSync(process.execPath, [STOP_HOOK], {
    input: JSON.stringify({ session_id: "stop-1", transcript_path: p, hook_event_name: "Stop" }),
    encoding: "utf8",
    env: process.env,
  });
  assert.strictEqual(r.status, 0);
  assert.strictEqual(String(r.stdout || "").trim(), "");
  const data = JSON.parse(fs.readFileSync(process.env.TMO_CTX_USAGE_FILE, "utf8"));
  assert.strictEqual(data.sessions["stop-1"].pct, 30);
  assert.strictEqual(data.sessions["stop-1"].cost.tokens, 60500);
});

const priced = (id, model, input, output, extra) =>
  Object.assign(
    { type: "assistant", message: { id, model, role: "assistant", usage: { input_tokens: input, output_tokens: output } } },
    extra || {}
  );

test("cost prices each model and counts a repeated message id once", () => {
  const p = transcript("e.jsonl", [
    priced("m1", "claude-opus-5-5", 1000000, 0),
    priced("m1", "claude-opus-5-5", 1000000, 0),
    priced("m2", "claude-haiku-5-5", 0, 1000000),
  ]);
  const c = costFromTranscript(p, null);
  assert.strictEqual(c.tokens, 2000000);
  assert.strictEqual(c.usd, 4.5); // opus 1M input $4 + haiku 1M output $0.50
  assert.deepStrictEqual(c.unpriced, []);
});

test("cost includes subagent transcripts and reads only new lines on the next call", () => {
  const p = transcript("f.jsonl", [priced("a", "claude-sonnet-5-5", 1000000, 0)]);
  const sub = path.join(TMP, "f", "subagents");
  fs.mkdirSync(sub, { recursive: true });
  fs.writeFileSync(path.join(sub, "agent-1.jsonl"), JSON.stringify(priced("s", "claude-haiku-5-5", 1000000, 0)) + "\n");
  const first = costFromTranscript(p, null);
  assert.strictEqual(first.usd, 2.1);
  fs.appendFileSync(p, JSON.stringify(priced("b", "claude-sonnet-5-5", 0, 100000)) + "\n");
  const second = costFromTranscript(p, first);
  assert.strictEqual(second.usd, 3.1);
  assert.strictEqual(costFromTranscript(p, second).usd, 3.1);
});

test("an unknown model counts in tokens and is listed unpriced", () => {
  const c = costFromTranscript(transcript("g.jsonl", [priced("x", "claude-opus-4-1", 10, 10)]), null);
  assert.strictEqual(c.usd, null);
  assert.strictEqual(c.tokens, 20);
  assert.deepStrictEqual(c.unpriced, ["claude-opus-4-1"]);
});

fs.rmSync(TMP, { recursive: true, force: true });

console.log("\n" + passed + " passed, " + failed + " failed");
process.exit(failed ? 1 : 0);
