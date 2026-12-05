#!/usr/bin/env node
"use strict";

/**
 * Tests for hooks/core/commit-guard.js and the git pre-commit hook.
 * Run: node hooks/tests/commit-guard.test.js
 */
const assert = require("assert");
const { spawnSync } = require("child_process");
const fs = require("fs");
const os = require("os");
const path = require("path");

const { decide } = require("../core/commit-guard.js");
const PRE_COMMIT = path.join(__dirname, "..", "git-hooks", "pre-commit");
// Ticket ids come from profile.json ticketPrefix, as the guard reads them.
const PREFIX = (() => {
  try {
    return String(JSON.parse(fs.readFileSync(path.join(__dirname, "..", "..", "profile.json"), "utf8")).ticketPrefix || "WI");
  } catch {
    return "WI";
  }
})();

function git(dir, args) {
  const r = spawnSync("git", ["-C", dir].concat(args), { encoding: "utf8" });
  if (r.status !== 0) throw new Error("git " + args.join(" ") + ": " + r.stderr);
  return r.stdout;
}

function write(dir, rel, text) {
  const p = path.join(dir, rel);
  fs.mkdirSync(path.dirname(p), { recursive: true });
  fs.writeFileSync(p, text || "x\n");
}

// A fake workflow clone (the two marker files) and an unrelated product repo.
const TMP = fs.mkdtempSync(path.join(os.tmpdir(), "commit-guard-"));
const WORKFLOW = path.join(TMP, "workflow");
const PRODUCT = path.join(TMP, "product");
for (const dir of [WORKFLOW, PRODUCT]) {
  fs.mkdirSync(dir, { recursive: true });
  git(dir, ["init", "-q"]);
}
write(WORKFLOW, "scripts/ticket/Assert-AgenticFlow.ps1", "# marker\n");
write(WORKFLOW, ".claude-plugin/plugin.json", "{}\n");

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

console.log("commit-guard tests");

test("denies git add -f of a ticket file in the workflow clone", () => {
  const d = decide({ command: "git add -f plans/WI12345-manifest.json", cwd: WORKFLOW });
  assert.strictEqual(d.action, "deny");
  assert.match(d.reason, /user-local/);
});

test("denies git add --force plans in the workflow clone", () => {
  assert.strictEqual(decide({ command: "git add --force plans", cwd: WORKFLOW }).action, "deny");
});

test("allows git add -f of a plans/ path in another repo", () => {
  assert.strictEqual(decide({ command: "git add -f plans/x.md", cwd: PRODUCT }).action, "allow");
});

test("allows a plain git add of an example", () => {
  assert.strictEqual(decide({ command: "git add plans/examples/WI00000-manifest.json", cwd: WORKFLOW }).action, "allow");
});

test("does not ask for a work item on a workflow-repo commit", () => {
  assert.strictEqual(decide({ command: 'git commit -m "Fix the gate"', cwd: WORKFLOW }).action, "allow");
});

test("asks for a work item on a product-repo commit", () => {
  const d = decide({ command: 'git commit -m "fix the thing"', cwd: PRODUCT });
  assert.strictEqual(d.action, "ask");
  assert.match(d.reason, /work-item id/);
});

test("allows a product-repo commit that names a work item", () => {
  assert.strictEqual(decide({ command: 'git commit -m "fix: thing [WI21952]"', cwd: PRODUCT }).action, "allow");
});

test("a work item in the directory does not count as the message's", () => {
  const ticketDir = path.join(PRODUCT, PREFIX + "12345");
  fs.mkdirSync(ticketDir, { recursive: true });
  const d = decide({ command: `cd "${ticketDir}" && git commit -m "fix the thing"`, cwd: PRODUCT });
  assert.strictEqual(d.action, "ask");
  assert.strictEqual(d.suggested, PREFIX + "#####");
});

test("reads a -F message file, not its path", () => {
  write(PRODUCT, "msg-ok.txt", "fix: thing [" + PREFIX + "21952]\n");
  write(PRODUCT, PREFIX + "21952-msg.txt", "fix: thing\n");
  assert.strictEqual(decide({ command: "git commit -F msg-ok.txt", cwd: PRODUCT }).action, "allow");
  assert.strictEqual(decide({ command: "git commit -F " + PREFIX + "21952-msg.txt", cwd: PRODUCT }).action, "ask");
});

test("reads the stdin message of git commit -F - (heredoc or here-string)", () => {
  const heredoc = "git commit -F - <<'EOF'\nfix: thing [" + PREFIX + "21952]\nEOF";
  assert.strictEqual(decide({ command: heredoc, cwd: PRODUCT }).action, "allow");
  const noTicket = "git commit -F - <<'EOF'\nfix: thing\nEOF";
  assert.strictEqual(decide({ command: noTicket, cwd: PRODUCT }).action, "ask");
});

test("echo of git commit is not a commit", () => {
  assert.strictEqual(decide({ command: 'echo "git commit -m x"', cwd: PRODUCT }).action, "allow");
});

test("denies a commit while a ticket file is staged, and pre-commit agrees", () => {
  write(WORKFLOW, "plans/WI12345-manifest.json", "{}\n");
  git(WORKFLOW, ["add", "-f", "plans/WI12345-manifest.json"]);
  const d = decide({ command: 'git commit -m "x"', cwd: WORKFLOW });
  assert.strictEqual(d.action, "deny");
  assert.match(d.reason, /WI12345-manifest\.json/);
  const hook = spawnSync(process.execPath, [PRE_COMMIT], { cwd: WORKFLOW, encoding: "utf8" });
  assert.strictEqual(hook.status, 1, "pre-commit should refuse");
  git(WORKFLOW, ["rm", "-q", "--cached", "plans/WI12345-manifest.json"]);
});

test("allows a commit that stages only an example, and pre-commit agrees", () => {
  write(WORKFLOW, "plans/examples/WI00000-bug-plan.md", "# example\n");
  git(WORKFLOW, ["add", "plans/examples/WI00000-bug-plan.md"]);
  assert.strictEqual(decide({ command: 'git commit -m "x"', cwd: WORKFLOW }).action, "allow");
  const hook = spawnSync(process.execPath, [PRE_COMMIT], { cwd: WORKFLOW, encoding: "utf8" });
  assert.strictEqual(hook.status, 0, "pre-commit should allow: " + hook.stderr);
});

// git's own pre-commit covers the secret scan and the plans check when the clone's
// core.hooksPath is its hooks/git-hooks, so the guard leaves both to git (one run per commit).
// The fixture's hook is a shim onto the real pre-commit, so a real `git commit` proves git blocks.
const SHIM_DIR = path.join(WORKFLOW, "hooks", "git-hooks");
fs.mkdirSync(SHIM_DIR, { recursive: true });
// Executable: outside Windows git skips a hook file without the execute bit.
fs.writeFileSync(path.join(SHIM_DIR, "pre-commit"), "#!/usr/bin/env node\nrequire(" + JSON.stringify(PRE_COMMIT) + ");\n");
fs.chmodSync(path.join(SHIM_DIR, "pre-commit"), 0o755);
const ELSEWHERE = fs.mkdtempSync(path.join(os.tmpdir(), "hooks-elsewhere-"));
fs.writeFileSync(path.join(ELSEWHERE, "pre-commit"), "#!/bin/sh\nexit 0\n");
fs.chmodSync(path.join(ELSEWHERE, "pre-commit"), 0o755);

function withHooksPath(value, fn) {
  if (value) git(WORKFLOW, ["config", "core.hooksPath", value]);
  try {
    fn();
  } finally {
    spawnSync("git", ["-C", WORKFLOW, "config", "--unset", "core.hooksPath"]);
  }
}

function realCommit(extra) {
  return spawnSync(
    "git",
    ["-C", WORKFLOW, "-c", "user.email=t@example.invalid", "-c", "user.name=t", "commit", "-q", "-m", "x"].concat(extra || []),
    { encoding: "utf8", timeout: 30000 }
  );
}

function withStagedPlan(fn) {
  write(WORKFLOW, "plans/WI12346-manifest.json", "{}\n");
  git(WORKFLOW, ["add", "-f", "plans/WI12346-manifest.json"]);
  try {
    fn();
  } finally {
    git(WORKFLOW, ["rm", "-q", "--cached", "plans/WI12346-manifest.json"]);
  }
}

test("hooksPath = hooks/git-hooks: the guard leaves a staged plan to git, and git's pre-commit blocks it", () => {
  withHooksPath("hooks/git-hooks", () =>
    withStagedPlan(() => {
      assert.strictEqual(decide({ command: 'git commit -m "x"', cwd: WORKFLOW }).action, "allow");
      const r = realCommit();
      assert.notStrictEqual(r.status, 0, "git commit should have been blocked by pre-commit");
      assert.match(String(r.stderr), /WI12346-manifest\.json is staged/);
    })
  );
});

test("hooksPath = hooks/git-hooks: the guard leaves a secret to git, and git's pre-commit blocks it", () => {
  const token = "gh" + "p_" + "A1b2C3d4E5f6G7h8I9j0K1l2M3n4O5p6Q7r8S9";
  write(WORKFLOW, "notes/leak.txt", "token=" + token + "\n");
  git(WORKFLOW, ["add", "notes/leak.txt"]);
  try {
    withHooksPath("hooks/git-hooks", () => {
      assert.strictEqual(decide({ command: 'git commit -m "x"', cwd: WORKFLOW }).action, "allow");
      const r = realCommit();
      assert.notStrictEqual(r.status, 0, "git commit should have been blocked by pre-commit");
      assert.ok(!String(r.stderr).includes(token), "pre-commit must not echo the token");
    });
  } finally {
    git(WORKFLOW, ["rm", "-q", "--cached", "notes/leak.txt"]);
  }
});

test("hooksPath = hooks/git-hooks but --no-verify / -n: the guard still denies", () => {
  withHooksPath("hooks/git-hooks", () =>
    withStagedPlan(() => {
      assert.strictEqual(decide({ command: 'git commit --no-verify -m "x"', cwd: WORKFLOW }).action, "deny");
      assert.strictEqual(decide({ command: 'git commit -n -m "x"', cwd: WORKFLOW }).action, "deny");
      assert.strictEqual(decide({ command: 'git commit -anm "x"', cwd: WORKFLOW }).action, "deny");
      assert.strictEqual(decide({ command: 'git -c core.hooksPath=x commit -m "x"', cwd: WORKFLOW }).action, "deny");
    })
  );
});

test("hooksPath unset: the guard runs the plans check", () => {
  withHooksPath(null, () =>
    withStagedPlan(() => assert.strictEqual(decide({ command: 'git commit -m "x"', cwd: WORKFLOW }).action, "deny"))
  );
});

test("hooksPath pointing elsewhere: the guard runs the plans check", () => {
  withHooksPath(ELSEWHERE, () =>
    withStagedPlan(() => assert.strictEqual(decide({ command: 'git commit -m "x"', cwd: WORKFLOW }).action, "deny"))
  );
});

test("a product repo is still scanned by the guard whatever its hooksPath", () => {
  const token = "gh" + "p_" + "A1b2C3d4E5f6G7h8I9j0K1l2M3n4O5p6Q7r8S9";
  write(PRODUCT, "leak.txt", "token=" + token + "\n");
  git(PRODUCT, ["add", "leak.txt"]);
  git(PRODUCT, ["config", "core.hooksPath", "hooks/git-hooks"]);
  try {
    assert.strictEqual(decide({ command: 'git commit -m "fix [WI1000]"', cwd: PRODUCT }).action, "deny");
  } finally {
    git(PRODUCT, ["config", "--unset", "core.hooksPath"]);
    git(PRODUCT, ["rm", "-q", "--cached", "leak.txt"]);
  }
});

fs.rmSync(ELSEWHERE, { recursive: true, force: true });
fs.rmSync(TMP, { recursive: true, force: true });

console.log("\n" + passed + " passed, " + failed + " failed");
process.exit(failed ? 1 : 0);
