#!/usr/bin/env node
"use strict";

/**
 * Tests for the git push gate (hooks/core/push-gate.js) through both IDE bridges.
 * Non-push commands must not spawn PowerShell. A push from a workflow clone whose
 * Assert-AgenticFlow fails must be denied, whichever Claude shell tool runs it.
 */
const assert = require("assert");
const { spawnSync } = require("child_process");
const fs = require("fs");
const os = require("os");
const path = require("path");

const HOOK = path.join(__dirname, "..", "..", "adapters", "cursor", "hooks", "git-push-agentic-flow.js");
const WORKFLOW_ROOT = path.resolve(__dirname, "..", "..");
// Scratch repos that run workflow scripts stay under the clone (ThreatLocker only lets .ps1 files run inside the repos).
const TEST_TMP_ROOT = path.join(WORKFLOW_ROOT, "tmp", "hook-tests");
fs.mkdirSync(TEST_TMP_ROOT, { recursive: true });
const { pushDirs, workflowRoot } = require("../core/push-gate.js");

// A throwaway git repo that is not the workflow repo (stands in for a product repo).
const OTHER_REPO = fs.mkdtempSync(path.join(os.tmpdir(), "push-gate-"));
spawnSync("git", ["-C", OTHER_REPO, "init", "-q"]);

// The Claude adapter speaks PreToolUse; the Cursor one speaks beforeShellExecution.
const CLAUDE_HOOK = path.join(__dirname, "..", "..", "adapters", "claude", "hooks", "git-push-agentic-flow.js");

function runHook(inputObj, extraArgs, timeout) {
  const hook = inputObj.tool_input ? CLAUDE_HOOK : HOOK;
  const args = [hook].concat(extraArgs || []);
  const result = spawnSync(process.execPath, args, {
    input: JSON.stringify(inputObj),
    encoding: "utf8",
    timeout: timeout || 8000,
  });
  if (result.error) throw result.error;
  const out = String(result.stdout || "").trim();
  let json = null;
  if (out) {
    try {
      json = JSON.parse(out);
    } catch {
      json = null;
    }
  }
  return { status: result.status, json, stdout: out, stderr: result.stderr };
}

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

console.log("git-push-agentic-flow.js smoke tests");

test("allows git status (Cursor)", () => {
  const out = runHook({ command: "git status" });
  assert.strictEqual(out.json.permission, "allow");
});

test("allows git commit (Cursor) — push matcher only", () => {
  const out = runHook({ command: 'git commit -m "wip"' });
  assert.strictEqual(out.json.permission, "allow");
});

test("ignores git status (Claude PreToolUse)", () => {
  const out = runHook({
    tool_input: { command: "git status" },
    hook_event_name: "PreToolUse",
  });
  assert.strictEqual(out.stdout, "");
  assert.strictEqual(out.status, 0);
});

test("pushDirs ignores git push that is not a command", () => {
  assert.deepStrictEqual(pushDirs('echo "git push origin HEAD"', OTHER_REPO), []);
  assert.deepStrictEqual(pushDirs("git log --grep=push", OTHER_REPO), []);
});

test("pushDirs follows cd and git -C", () => {
  assert.deepStrictEqual(pushDirs("git push", OTHER_REPO), [OTHER_REPO]);
  assert.deepStrictEqual(pushDirs(`cd "${WORKFLOW_ROOT}" && git push`, OTHER_REPO), [WORKFLOW_ROOT]);
  assert.deepStrictEqual(pushDirs(`git -C "${WORKFLOW_ROOT}" push origin HEAD`, OTHER_REPO), [WORKFLOW_ROOT]);
});

test("workflowRoot recognises only the workflow clone", () => {
  assert.strictEqual(workflowRoot(OTHER_REPO), null);
  assert.strictEqual(workflowRoot(path.join(WORKFLOW_ROOT, "scripts")), WORKFLOW_ROOT);
});

test("allows a push from another repo without running the assert (Claude)", () => {
  const started = Date.now();
  const out = runHook({
    tool_input: { command: "git push origin HEAD" },
    hook_event_name: "PreToolUse",
    cwd: OTHER_REPO,
  });
  assert.strictEqual(out.stdout, "");
  assert.strictEqual(out.status, 0);
  assert.ok(Date.now() - started < 5000, "should not have spawned the PowerShell assert");
});

test("allows a push from another repo (Cursor)", () => {
  const out = runHook({ command: "git push", cwd: OTHER_REPO });
  assert.strictEqual(out.json.permission, "allow");
});

// A fake workflow clone whose Assert-AgenticFlow always fails, so a push from it must be
// denied. It lives under this repo's gitignored tmp/ because an application allowlist may
// only let .ps1 files run inside the repos (an os.tmpdir() script would be blocked, not failed).
const FAILING_PARENT = path.join(WORKFLOW_ROOT, "tmp", "hook-tests");
fs.mkdirSync(FAILING_PARENT, { recursive: true });
const FAILING_FLOW = fs.mkdtempSync(path.join(FAILING_PARENT, "failing-flow-"));
spawnSync("git", ["-C", FAILING_FLOW, "init", "-q"]);
fs.mkdirSync(path.join(FAILING_FLOW, ".claude-plugin"), { recursive: true });
fs.writeFileSync(path.join(FAILING_FLOW, ".claude-plugin", "plugin.json"), "{}\n");
fs.mkdirSync(path.join(FAILING_FLOW, "scripts", "ticket"), { recursive: true });
fs.writeFileSync(
  path.join(FAILING_FLOW, "scripts", "ticket", "Assert-AgenticFlow.ps1"),
  "param([string]$Root)\nWrite-Output '[FAIL] Agentic flow: 1 violation(s): fixture-violation'\nexit 1\n"
);
const HAS_PWSH = !spawnSync("pwsh", ["-NoProfile", "-Command", "exit 0"], { timeout: 15000 }).error;

function testNeedsPwsh(name, fn) {
  if (HAS_PWSH) return test(name, fn);
  console.log("  - " + name + " (skipped: no pwsh on PATH)");
}

test("failsClosed is true only for a push from a workflow clone", () => {
  const { failsClosed } = require("../core/push-gate.js");
  assert.strictEqual(failsClosed("git push", FAILING_FLOW), true);
  assert.strictEqual(failsClosed("git push", OTHER_REPO), false);
  assert.strictEqual(failsClosed("git status", FAILING_FLOW), false);
});

testNeedsPwsh("denies a Cursor push from a clone whose assert fails", () => {
  const out = runHook({ command: "git push origin HEAD", cwd: FAILING_FLOW }, [], 60000);
  assert.strictEqual(out.json && out.json.permission, "deny", "expected deny, got: " + out.stdout);
  assert.match(out.json.user_message, /agentic-flow/i);
  assert.match(out.json.user_message, /fixture-violation/);
});

testNeedsPwsh("denies a Claude Bash-tool push from that clone", () => {
  const out = runHook(
    { tool_name: "Bash", tool_input: { command: "git push" }, hook_event_name: "PreToolUse", cwd: FAILING_FLOW },
    [],
    60000
  );
  assert.strictEqual(out.json && out.json.hookSpecificOutput.permissionDecision, "deny", "got: " + out.stdout);
});

testNeedsPwsh("denies a Claude PowerShell-tool push (Set-Location; git push) from that clone", () => {
  const out = runHook(
    {
      tool_name: "PowerShell",
      tool_input: { command: `Set-Location -LiteralPath "${FAILING_FLOW}"; git push origin HEAD` },
      hook_event_name: "PreToolUse",
      cwd: OTHER_REPO,
    },
    [],
    60000
  );
  assert.strictEqual(out.json && out.json.hookSpecificOutput.permissionDecision, "deny", "got: " + out.stdout);
  assert.match(out.json.hookSpecificOutput.permissionDecisionReason, /fixture-violation/);
});

test("Claude hooks.json routes PowerShell-tool commands to both git hooks", () => {
  const cfg = JSON.parse(
    fs.readFileSync(path.join(WORKFLOW_ROOT, "adapters", "claude", "hooks", "hooks.json"), "utf8")
  );
  const groups = cfg.hooks.PreToolUse.filter((g) => new RegExp("^(?:" + g.matcher + ")$").test("PowerShell"));
  const commands = groups.flatMap((g) => g.hooks.map((h) => h.command));
  assert.strictEqual(commands.length, 1, "one node process per shell call, got: " + commands.join(", "));
  assert.match(commands[0], /git-guard\.js/);
});

testNeedsPwsh("git-guard: a commit question does not hide a push deny in the same command", () => {
  const { decide } = require(path.join(WORKFLOW_ROOT, "adapters", "claude", "hooks", "git-guard.js"));
  const out = decide({
    tool_name: "Bash",
    tool_input: { command: 'git commit -m "no ticket" && git push' },
    cwd: FAILING_FLOW,
  });
  assert.strictEqual(out && out.hookSpecificOutput.permissionDecision, "deny");
  assert.match(out.hookSpecificOutput.permissionDecisionReason, /fixture-violation/);
});

test("git-guard: a command without git exits without running either guard", () => {
  const { decide } = require(path.join(WORKFLOW_ROOT, "adapters", "claude", "hooks", "git-guard.js"));
  assert.strictEqual(decide({ tool_name: "PowerShell", tool_input: { command: "Get-ChildItem" }, cwd: FAILING_FLOW }), null);
});

test("Cursor matchers fire for git -C and git -c forms", () => {
  const cfg = JSON.parse(fs.readFileSync(path.join(WORKFLOW_ROOT, "hooks.json"), "utf8"));
  const byScript = (name) => cfg.hooks.beforeShellExecution.find((h) => h.command.includes(name)).matcher;
  const push = new RegExp(byScript("git-push-agentic-flow.js"));
  const commit = new RegExp(byScript("git-commit-ticket.js"));
  assert.ok(push.test('git -C "C:\\repos\\workflow" push origin HEAD'));
  assert.ok(push.test("git -c core.sshCommand=ssh push"));
  assert.ok(commit.test('git -C x commit -m "y"'));
  assert.ok(!push.test("git status"));
});

// A product repo on a ticket branch. Its manifest lives in this clone's plans/ (user-local,
// gitignored), the way a real ticket's does; the test removes it afterwards.
// Ticket ids come from profile.json ticketPrefix, as the gate reads them.
const TICKET = (() => {
  try {
    return String(JSON.parse(fs.readFileSync(path.join(WORKFLOW_ROOT, "profile.json"), "utf8")).ticketPrefix || "TICKET-");
  } catch {
    return "TICKET-";
  }
})() + "99997";
const TICKET_REPO = fs.mkdtempSync(path.join(os.tmpdir(), "push-ticket-"));
spawnSync("git", ["-C", TICKET_REPO, "init", "-q", "-b", TICKET]);
spawnSync("git", ["-C", TICKET_REPO, "-c", "user.email=t@example.com", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "init"]);
const TICKET_MANIFEST = path.join(WORKFLOW_ROOT, "plans", TICKET + "-manifest.json");

test("allows a ticket-branch push when the ticket has no manifest here", () => {
  const out = runHook({ command: "git push", cwd: TICKET_REPO });
  assert.strictEqual(out.json.permission, "allow");
});

testNeedsPwsh("denies a ticket-branch push whose work has no verify receipt (prepush)", () => {
  fs.writeFileSync(
    TICKET_MANIFEST,
    JSON.stringify({ mode: "branch", workType: "bug", affectedRepos: [{ repo: "app", local: true, path: TICKET_REPO }] })
  );
  try {
    const out = runHook(
      { tool_name: "PowerShell", tool_input: { command: "git push -u origin " + TICKET }, hook_event_name: "PreToolUse", cwd: TICKET_REPO },
      [],
      60000
    );
    const h = out.json && out.json.hookSpecificOutput;
    assert.strictEqual(h && h.permissionDecision, "deny", "got: " + out.stdout);
    assert.ok(h.permissionDecisionReason.includes(TICKET + " is not ready to leave this machine"), h.permissionDecisionReason);
    assert.match(h.permissionDecisionReason, /no verify results/);
  } finally {
    fs.rmSync(TICKET_MANIFEST, { force: true });
  }
});

// One Assert-AgenticFlow run per push. A clone whose core.hooksPath is its own hooks/git-hooks
// gets the assert from git's pre-push, so the IDE gate skips it; unset or elsewhere, the gate
// runs it. The fixture's assert fails and counts its runs; its pre-push is a shim onto the real one.
const { gate } = require("../core/push-gate.js");
const { gitRunsHook, hookRunnable } = require("../core/git-target.js");
const REAL_PRE_PUSH = path.join(WORKFLOW_ROOT, "hooks", "git-hooks", "pre-push");
const COUNTING = fs.mkdtempSync(path.join(TEST_TMP_ROOT, "counting-flow-"));
const REMOTE = fs.mkdtempSync(path.join(TEST_TMP_ROOT, "counting-remote-"));
const RUNS = path.join(COUNTING, ".git", "assert-runs.txt");
spawnSync("git", ["-C", REMOTE, "init", "-q", "--bare"]);
spawnSync("git", ["-C", COUNTING, "init", "-q", "-b", "main"]);
fs.mkdirSync(path.join(COUNTING, ".claude-plugin"), { recursive: true });
fs.writeFileSync(path.join(COUNTING, ".claude-plugin", "plugin.json"), "{}\n");
fs.mkdirSync(path.join(COUNTING, "scripts", "ticket"), { recursive: true });
fs.writeFileSync(
  path.join(COUNTING, "scripts", "ticket", "Assert-AgenticFlow.ps1"),
  "param([string]$Root)\nAdd-Content -LiteralPath (Join-Path $Root '.git/assert-runs.txt') -Value 'run'\n" +
    "Write-Output '[FAIL] Agentic flow: 1 violation(s): fixture-violation'\nexit 1\n"
);
fs.mkdirSync(path.join(COUNTING, "hooks", "git-hooks"), { recursive: true });
fs.writeFileSync(
  path.join(COUNTING, "hooks", "git-hooks", "pre-push"),
  "#!/usr/bin/env node\nrequire(" + JSON.stringify(REAL_PRE_PUSH) + ");\n"
);
// Executable: outside Windows git skips a hook file without the execute bit.
fs.chmodSync(path.join(COUNTING, "hooks", "git-hooks", "pre-push"), 0o755);
spawnSync("git", ["-C", COUNTING, "add", "-A"]);
spawnSync("git", ["-C", COUNTING, "-c", "user.email=t@example.invalid", "-c", "user.name=t", "commit", "-q", "-m", "init"]);
spawnSync("git", ["-C", COUNTING, "remote", "add", "origin", REMOTE]);
const ELSEWHERE_HOOKS = fs.mkdtempSync(path.join(TEST_TMP_ROOT, "hooks-elsewhere-"));
fs.writeFileSync(path.join(ELSEWHERE_HOOKS, "pre-push"), "#!/bin/sh\nexit 0\n");
fs.chmodSync(path.join(ELSEWHERE_HOOKS, "pre-push"), 0o755);

function setHooksPath(value) {
  if (value) spawnSync("git", ["-C", COUNTING, "config", "core.hooksPath", value]);
  else spawnSync("git", ["-C", COUNTING, "config", "--unset", "core.hooksPath"]);
}
function assertRuns() {
  return fs.existsSync(RUNS) ? fs.readFileSync(RUNS, "utf8").split(/\r?\n/).filter(Boolean).length : 0;
}
const call = (args, opts) => ({ dir: COUNTING, args: args || "", opts: opts || "" });

test("hookRunnable: a hook without the execute bit is not runnable outside Windows", () => {
  const dir = fs.mkdtempSync(path.join(TEST_TMP_ROOT, "hook-mode-"));
  const file = path.join(dir, "pre-push");
  fs.writeFileSync(file, "#!/bin/sh\nexit 0\n");
  try {
    assert.strictEqual(hookRunnable(path.join(dir, "missing")), false, "missing file");
    assert.strictEqual(hookRunnable(file, "win32"), true, "Git for Windows runs any hook file");
    fs.chmodSync(file, 0o755);
    assert.strictEqual(hookRunnable(file, "linux"), true, "executable");
    if (process.platform !== "win32") {
      // Windows has no execute bit to clear; the ubuntu CI leg checks this case.
      fs.chmodSync(file, 0o644);
      assert.strictEqual(hookRunnable(file, "linux"), false, "not executable: git would skip it");
    }
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("gitRunsHook: true only when hooksPath is this clone's hooks/git-hooks and the call keeps hooks", () => {
  try {
    setHooksPath(null);
    assert.strictEqual(gitRunsHook(COUNTING, "pre-push", call()), false, "unset");
    setHooksPath(ELSEWHERE_HOOKS);
    assert.strictEqual(gitRunsHook(COUNTING, "pre-push", call()), false, "elsewhere");
    setHooksPath("hooks/git-hooks");
    assert.strictEqual(gitRunsHook(COUNTING, "pre-push", call("origin HEAD")), true, "relative");
    assert.strictEqual(gitRunsHook(COUNTING, "pre-push", call("--no-verify origin HEAD")), false, "--no-verify");
    assert.strictEqual(gitRunsHook(COUNTING, "pre-push", call("--no-ver")), false, "--no-verify prefix");
    assert.strictEqual(gitRunsHook(COUNTING, "pre-push", call("", "-c core.hooksPath=/dev/null")), false, "-c override");
    assert.strictEqual(gitRunsHook(COUNTING, "pre-commit", call()), false, "hook file missing");
    setHooksPath(path.join(COUNTING, "hooks", "git-hooks").split(path.sep).join("/"));
    assert.strictEqual(gitRunsHook(COUNTING, "pre-push", call()), true, "absolute");
  } finally {
    setHooksPath(null);
  }
});

test("hooksPath = hooks/git-hooks: the IDE gate leaves the assert to git's pre-push", () => {
  setHooksPath("hooks/git-hooks");
  try {
    const started = Date.now();
    assert.strictEqual(gate("git push origin main", COUNTING), null);
    assert.strictEqual(assertRuns(), 0, "the gate must not run the assert itself");
    assert.ok(Date.now() - started < 5000, "should not have spawned the PowerShell assert");
  } finally {
    setHooksPath(null);
  }
});

testNeedsPwsh("hooksPath = hooks/git-hooks: Claude hook + git push run the assert once, and git still blocks", () => {
  setHooksPath("hooks/git-hooks");
  fs.rmSync(RUNS, { force: true });
  try {
    const out = runHook(
      { tool_name: "Bash", tool_input: { command: "git push origin main" }, hook_event_name: "PreToolUse", cwd: COUNTING },
      [],
      60000
    );
    assert.strictEqual(out.stdout, "", "the Claude hook should stay silent, got: " + out.stdout);
    const pushed = spawnSync("git", ["-C", COUNTING, "push", "origin", "main"], { encoding: "utf8", timeout: 120000 });
    assert.notStrictEqual(pushed.status, 0, "git's pre-push should have blocked the push");
    assert.match(String(pushed.stderr), /fixture-violation/);
    assert.strictEqual(assertRuns(), 1, "one assert run per push");
  } finally {
    setHooksPath(null);
  }
});

testNeedsPwsh("hooksPath = hooks/git-hooks but --no-verify: the IDE gate runs the assert and denies", () => {
  setHooksPath("hooks/git-hooks");
  try {
    const failed = gate("git push --no-verify origin main", COUNTING);
    assert.ok(failed && !failed.ok, "expected the gate to fail");
    assert.match(failed.output, /fixture-violation/);
  } finally {
    setHooksPath(null);
  }
});

testNeedsPwsh("hooksPath unset: the IDE gate runs the assert and denies", () => {
  fs.rmSync(RUNS, { force: true });
  const failed = gate("git push origin main", COUNTING);
  assert.ok(failed && !failed.ok, "expected the gate to fail");
  assert.match(failed.output, /fixture-violation/);
  assert.strictEqual(assertRuns(), 1);
});

testNeedsPwsh("hooksPath pointing elsewhere: the IDE gate runs the assert and denies", () => {
  setHooksPath(ELSEWHERE_HOOKS);
  try {
    const failed = gate("git push origin main", COUNTING);
    assert.ok(failed && !failed.ok, "expected the gate to fail");
    assert.match(failed.output, /fixture-violation/);
  } finally {
    setHooksPath(null);
  }
});

// git's pre-push on a push that only deletes remote refs: no commit leaves, so no gate runs,
// even though this fixture's assert would fail. A push that also sends a commit is still gated.
function remoteHas(ref) {
  return spawnSync("git", ["-C", REMOTE, "rev-parse", "--verify", "-q", ref]).status === 0;
}

test("git pre-push: a delete-only push goes through without running the assert", () => {
  setHooksPath(null);
  for (const b of ["gone-a", "gone-b"]) spawnSync("git", ["-C", COUNTING, "push", "-q", "origin", "main:refs/heads/" + b]);
  assert.ok(remoteHas("refs/heads/gone-a") && remoteHas("refs/heads/gone-b"), "fixture branches pushed");
  setHooksPath("hooks/git-hooks");
  fs.rmSync(RUNS, { force: true });
  try {
    const pushed = spawnSync("git", ["-C", COUNTING, "push", "origin", "--delete", "gone-a", "gone-b"], {
      encoding: "utf8",
      timeout: 60000,
    });
    assert.strictEqual(pushed.status, 0, "delete-only push should pass, stderr: " + pushed.stderr);
    assert.match(String(pushed.stderr), /only deletes remote refs/);
    assert.strictEqual(assertRuns(), 0, "the assert must not run for a delete-only push");
    assert.ok(!remoteHas("refs/heads/gone-a") && !remoteHas("refs/heads/gone-b"), "both branches deleted");
  } finally {
    setHooksPath(null);
  }
});

testNeedsPwsh("git pre-push: a delete pushed together with a commit still runs the assert and blocks", () => {
  setHooksPath(null);
  spawnSync("git", ["-C", COUNTING, "push", "-q", "origin", "main:refs/heads/gone-c"]);
  setHooksPath("hooks/git-hooks");
  fs.rmSync(RUNS, { force: true });
  try {
    const pushed = spawnSync("git", ["-C", COUNTING, "push", "origin", "main:refs/heads/kept", ":refs/heads/gone-c"], {
      encoding: "utf8",
      timeout: 120000,
    });
    assert.notStrictEqual(pushed.status, 0, "a push that sends a commit must stay gated");
    assert.match(String(pushed.stderr), /fixture-violation/);
    assert.strictEqual(assertRuns(), 1);
    assert.ok(remoteHas("refs/heads/gone-c"), "the blocked push deleted nothing");
  } finally {
    setHooksPath(null);
  }
});

// A gate spawn that hits its timeout still blocks, but says it timed out: it found no violation.
const { runAssert, denyMessage, GATE_TIMEOUT_MS } = require("../core/push-gate.js");
const pwshHost = () => "pwsh";
const spawnError = (code, message) => () => ({ error: Object.assign(new Error(message), { code }), stdout: "", stderr: "" });

test("runAssert: a timed-out spawn blocks and reports a timeout, not violations", () => {
  let seenTimeout = null;
  const r = runAssert(COUNTING, {
    findHost: pwshHost,
    spawn: (cmd, args, opts) => {
      seenTimeout = opts.timeout;
      return spawnError("ETIMEDOUT", "spawnSync pwsh ETIMEDOUT")();
    },
  });
  assert.strictEqual(seenTimeout, GATE_TIMEOUT_MS);
  assert.strictEqual(r.ok, false, "a timeout still fails closed");
  assert.strictEqual(r.timedOut, true);
  const msg = denyMessage(r.output, r);
  assert.match(msg, /Assert-AgenticFlow\.ps1 timed out after 120 s/);
  assert.match(msg, /no violation was found or ruled out/);
  assert.doesNotMatch(msg, /agentic-flow checks failed/);
});

test("runAssert: another spawn error keeps the failed-checks wording", () => {
  const r = runAssert(COUNTING, { findHost: pwshHost, spawn: spawnError("ENOENT", "spawnSync pwsh ENOENT") });
  assert.strictEqual(r.ok, false);
  assert.ok(!r.timedOut);
  assert.match(denyMessage(r.output, r), /agentic-flow checks failed[\s\S]*ENOENT/);
});

test("runAssert: a passing or failing exit is not a timeout", () => {
  const pass = runAssert(COUNTING, { findHost: pwshHost, spawn: () => ({ status: 0, stdout: "[PASS]", stderr: "" }) });
  assert.deepStrictEqual(pass, { ok: true, output: "[PASS]" });
  const fail = runAssert(COUNTING, { findHost: pwshHost, spawn: () => ({ status: 1, stdout: "[FAIL] x", stderr: "" }) });
  assert.strictEqual(fail.ok, false);
  assert.ok(!fail.timedOut);
});

fs.rmSync(COUNTING, { recursive: true, force: true });
fs.rmSync(REMOTE, { recursive: true, force: true });
fs.rmSync(ELSEWHERE_HOOKS, { recursive: true, force: true });
fs.rmSync(OTHER_REPO, { recursive: true, force: true });
fs.rmSync(FAILING_FLOW, { recursive: true, force: true });
fs.rmSync(TICKET_REPO, { recursive: true, force: true });

console.log("\n" + passed + " passed, " + failed + " failed");
process.exit(failed ? 1 : 0);
