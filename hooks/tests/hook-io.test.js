#!/usr/bin/env node
"use strict";

/**
 * Tests for hooks/core/hook-io.js, the stdin and ticket-lookup plumbing the adapter hooks share.
 *
 * Tests: readStdin hands over the whole stdin (several chunks, empty input); ticketFrom finds the
 * first WI id, skips empty values, needs four or more digits, and returns null when none is found.
 * Run: node hooks/tests/hook-io.test.js
 */

const assert = require("assert");
const { spawnSync } = require("child_process");
const path = require("path");

const CORE = path.join(__dirname, "..", "core", "hook-io.js");
const { ticketFrom } = require(CORE);

function echoThroughReadStdin(input) {
  const script =
    "const { readStdin } = require(" + JSON.stringify(CORE) + ");" +
    "readStdin((raw) => process.stdout.write(JSON.stringify({ raw })));";
  const result = spawnSync(process.execPath, ["-e", script], { input, encoding: "utf8", timeout: 5000 });
  if (result.error) throw result.error;
  return JSON.parse(result.stdout).raw;
}

let passed = 0;
let failed = 0;

function test(name, fn) {
  try {
    fn();
    console.log(`  ok ${name}`);
    passed++;
  } catch (err) {
    console.error(`  FAIL ${name}`);
    console.error(`    ${err.message}`);
    failed++;
  }
}

console.log("hook-io");

test("readStdin hands over the whole input", () => {
  const big = JSON.stringify({ cwd: "C:/source/repos", pad: "x".repeat(200000) });
  assert.strictEqual(echoThroughReadStdin(big), big);
});

test("readStdin hands over an empty string for empty input", () => {
  assert.strictEqual(echoThroughReadStdin(""), "");
});

test("ticketFrom finds the first WI id across the values", () => {
  assert.strictEqual(ticketFrom(["C:/source/worktrees/WI26252", "WI11111"]), "WI26252");
});

test("ticketFrom skips empty and missing values", () => {
  assert.strictEqual(ticketFrom([undefined, "", null, "repo wi24410 window"]), "WI24410");
});

test("ticketFrom needs four or more digits and a word boundary", () => {
  assert.strictEqual(ticketFrom(["WI123", "XWI12345"]), null);
});

test("ticketFrom returns null for no values", () => {
  assert.strictEqual(ticketFrom([]), null);
  assert.strictEqual(ticketFrom(undefined), null);
});

console.log(`\n${passed} passed, ${failed} failed`);
process.exit(failed ? 1 : 0);
