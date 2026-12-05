#!/usr/bin/env node
"use strict";

/**
 * Tests for hooks/core/impacted-tests.js (git pre-push runs only the affected Pester files).
 * The spawn and the pwsh lookup are stubbed; nothing runs PowerShell.
 * Run: node hooks/tests/impacted-tests.test.js
 */
const assert = require("assert");
const fs = require("fs");
const path = require("path");

const {
  runImpactedTests,
  pushedShas,
  onlyDeletes,
  checkPushedIsHead,
  SELECTOR_REL,
  TIMEOUT_MS,
} = require("../core/impacted-tests.js");

const REPO = path.join(__dirname, "..", "..");
let passed = 0;
let failed = 0;
function test(name, fn) {
  try {
    fn();
    passed++;
    console.log("  ok  " + name);
  } catch (e) {
    failed++;
    console.log("  FAIL " + name + "\n       " + (e && e.message));
  }
}

const host = () => "pwsh";

test("the selector the hook calls exists in this repo", () => {
  assert.ok(fs.existsSync(path.join(REPO, SELECTOR_REL)));
});

test("runs the selector with -Root and -Run, streaming output, with a long timeout", () => {
  let seen = null;
  const r = runImpactedTests(REPO, {
    findHost: host,
    spawn: (cmd, args, opts) => {
      seen = { cmd, args, opts };
      return { status: 0 };
    },
  });
  assert.deepStrictEqual(r, { ok: true, reason: "" });
  assert.strictEqual(seen.cmd, "pwsh");
  assert.ok(seen.args.includes("-Run"));
  assert.strictEqual(seen.args[seen.args.indexOf("-Root") + 1], REPO);
  assert.strictEqual(seen.args[seen.args.indexOf("-File") + 1], path.join(REPO, SELECTOR_REL));
  assert.deepStrictEqual(seen.opts.stdio, ["ignore", "inherit", "inherit"]);
  assert.strictEqual(seen.opts.timeout, TIMEOUT_MS);
});

test("the test run does not inherit the hook's GIT_DIR and friends", () => {
  let seenEnv = null;
  runImpactedTests(REPO, {
    findHost: host,
    env: { PATH: "/bin", GIT_DIR: "/r/.git", git_work_tree: "/r", GIT_INDEX_FILE: "i", GIT_AUTHOR_NAME: "keep" },
    spawn: (cmd, args, opts) => {
      seenEnv = opts.env;
      return { status: 0 };
    },
  });
  assert.deepStrictEqual(seenEnv, { PATH: "/bin", GIT_AUTHOR_NAME: "keep" });
});

test("a failing test run blocks", () => {
  const r = runImpactedTests(REPO, { findHost: host, spawn: () => ({ status: 1 }) });
  assert.strictEqual(r.ok, false);
  assert.match(r.reason, /failed/);
});

test("a spawn error (timeout) blocks", () => {
  const r = runImpactedTests(REPO, { findHost: host, spawn: () => ({ error: new Error("spawnSync pwsh ETIMEDOUT") }) });
  assert.strictEqual(r.ok, false);
  assert.match(r.reason, /ETIMEDOUT/);
});

test("no pwsh skips without blocking", () => {
  const r = runImpactedTests(REPO, {
    findHost: () => null,
    spawn: () => {
      throw new Error("must not spawn");
    },
  });
  assert.strictEqual(r.ok, true);
  assert.strictEqual(r.skipped, true);
});

test("a clone without the selector skips without blocking", () => {
  const r = runImpactedTests(path.join(REPO, "tmp", "no-such-clone"), { findHost: host });
  assert.strictEqual(r.ok, true);
  assert.strictEqual(r.skipped, true);
});

const A = "a".repeat(40);
const B = "b".repeat(40);
const Z = "0".repeat(40);

test("pushedShas reads local shas from pre-push stdin and drops deletes", () => {
  const stdin =
    "refs/heads/x " + A + " refs/heads/x " + Z + "\n" +
    "(delete) " + Z + " refs/heads/old " + B + "\r\n" +
    "refs/tags/t " + A + " refs/tags/t " + Z + "\n";
  assert.deepStrictEqual(pushedShas(stdin), [A]);
  assert.deepStrictEqual(pushedShas(""), []);
});

test("onlyDeletes: true only when every pushed ref is a delete", () => {
  const del = (ref) => "(delete) " + Z + " refs/heads/" + ref + " " + B + "\n";
  assert.strictEqual(onlyDeletes(del("a") + del("b").replaceAll("\n", "\r\n")), true, "two deletes");
  assert.strictEqual(onlyDeletes(del("a") + "refs/heads/x " + A + " refs/heads/x " + Z + "\n"), false, "delete plus a push");
  assert.strictEqual(onlyDeletes("refs/heads/x " + A + " refs/heads/x " + Z + "\n"), false, "a push");
  assert.strictEqual(onlyDeletes(""), false, "nothing on stdin is not a delete");
  assert.strictEqual(onlyDeletes("garbage\n"), false, "no ref line");
});

test("runs when the pushed commit is the checked-out HEAD", () => {
  assert.deepStrictEqual(checkPushedIsHead("refs/heads/x " + A + " refs/heads/x " + Z + "\n", A + "\n"), { run: true });
});

test("skips, naming both commits, when another branch is pushed", () => {
  const r = checkPushedIsHead("refs/heads/other " + B + " refs/heads/other " + Z + "\n", A);
  assert.strictEqual(r.run, false);
  assert.match(r.reason, /bbbbbbbbbbbb is not the checked-out HEAD aaaaaaaaaaaa/);
  assert.match(r.reason, /worktree/);
});

test("skips when HEAD plus another branch are pushed together", () => {
  const stdin = "refs/heads/x " + A + " refs/heads/x " + Z + "\nrefs/heads/y " + B + " refs/heads/y " + Z + "\n";
  assert.strictEqual(checkPushedIsHead(stdin, A).run, false);
});

test("skips a delete-only push and an unknown HEAD", () => {
  assert.strictEqual(checkPushedIsHead("(delete) " + Z + " refs/heads/old " + B + "\n", A).run, false);
  assert.strictEqual(checkPushedIsHead("refs/heads/x " + A + " refs/heads/x " + Z + "\n", "").run, false);
});

console.log("\n" + passed + " passed, " + failed + " failed");
process.exit(failed ? 1 : 0);
