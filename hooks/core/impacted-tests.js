"use strict";

/**
 * Runs the Pester files a push's changes can reach (scripts/ticket/Select-ImpactedTests.ps1 -Run),
 * so a push runs the tests that matter, not the whole suite. Names no IDE.
 *
 * git's pre-push calls this after Assert-AgenticFlow passes, and only when the pushed commit is
 * the checked-out HEAD (checkPushedIsHead). The selector diffs the work tree against the
 * merge-base with origin/main; a docs-only push runs no Pester. Output streams to the terminal
 * because a slice can take minutes. Without pwsh it skips: CI still runs the tests.
 */

const { spawnSync } = require("child_process");
const fs = require("fs");
const path = require("path");
const { findPowerShell } = require("./pwsh.js");

const SELECTOR_REL = path.join("scripts", "ticket", "Select-ImpactedTests.ps1");
const TIMEOUT_MS = 20 * 60 * 1000;

// git exports these to a hook. Left in place, every test that builds its own throwaway repo
// would run its git commands against the repo being pushed ("must be run in a work tree").
const GIT_REPO_VARS = [
  "GIT_DIR",
  "GIT_WORK_TREE",
  "GIT_INDEX_FILE",
  "GIT_PREFIX",
  "GIT_COMMON_DIR",
  "GIT_OBJECT_DIRECTORY",
  "GIT_ALTERNATE_OBJECT_DIRECTORIES",
  "GIT_QUARANTINE_PATH",
  "GIT_NAMESPACE",
];

const ZERO_SHA = /^0+$/;

/**
 * The commits a push sends, from the pre-push stdin lines
 * "<local ref> <local sha> <remote ref> <remote sha>". Deletes (an all-zero local sha) are left out.
 */
function pushedShas(stdinText) {
  const shas = [];
  for (const line of String(stdinText || "").split(/\r?\n/)) {
    const parts = line.trim().split(/\s+/);
    if (parts.length < 4) continue;
    if (!ZERO_SHA.test(parts[1]) && shas.indexOf(parts[1]) === -1) shas.push(parts[1]);
  }
  return shas;
}

/**
 * True when the pre-push stdin names at least one ref and every ref is a delete
 * (`git push origin --delete a b`): no commit leaves the machine, so there is nothing to gate.
 */
function onlyDeletes(stdinText) {
  let refs = 0;
  for (const line of String(stdinText || "").split(/\r?\n/)) {
    const parts = line.trim().split(/\s+/);
    if (parts.length < 4) continue;
    if (!ZERO_SHA.test(parts[1])) return false;
    refs++;
  }
  return refs > 0;
}

/**
 * Whether the checked-out tree is what is being pushed. The selector and Pester read the work tree,
 * so a push of another branch (`git push origin other`) would test HEAD instead. Then the run is
 * skipped with a reason, never run against the wrong code.
 * @returns {{ run: boolean, reason?: string }}
 */
function checkPushedIsHead(stdinText, headSha) {
  const shas = pushedShas(stdinText);
  if (!shas.length) return { run: false, reason: "nothing but deletes is being pushed" };
  const head = String(headSha || "").trim();
  const other = shas.filter((s) => s !== head);
  if (!head || other.length) {
    return {
      run: false,
      reason:
        "the pushed commit " + (other[0] || shas[0]).slice(0, 12) + " is not the checked-out HEAD " +
        (head ? head.slice(0, 12) : "(unknown)") + ", so the work tree is not what is being pushed. " +
        "Push it from a worktree where that branch is checked out to test it",
    };
  }
  return { run: true };
}

/** A copy of env without the variables that pin git to the pushing repo (any case, for Windows). */
function cleanGitEnv(env) {
  const out = {};
  for (const [k, v] of Object.entries(env || {})) {
    if (GIT_REPO_VARS.indexOf(k.toUpperCase()) === -1) out[k] = v;
  }
  return out;
}

/**
 * @param {string} root workflow clone root
 * @param {{ spawn?: Function, findHost?: Function }} [deps] seams for tests
 * @returns {{ ok: boolean, skipped?: boolean, reason?: string }}
 */
function runImpactedTests(root, deps = {}) {
  const spawn = deps.spawn || spawnSync;
  const findHost = deps.findHost || findPowerShell;
  const env = cleanGitEnv(deps.env || process.env);
  const selector = path.join(root, SELECTOR_REL);
  if (!fs.existsSync(selector)) return { ok: true, skipped: true, reason: "selector not found" };
  const host = findHost();
  if (!host) return { ok: true, skipped: true, reason: "PowerShell 7 (pwsh) is not on PATH" };
  const r = spawn(host, ["-NoProfile", "-NonInteractive", "-File", selector, "-Root", root, "-Run"], {
    cwd: root,
    env,
    stdio: ["ignore", "inherit", "inherit"],
    timeout: TIMEOUT_MS,
  });
  if (r.error) return { ok: false, reason: String(r.error.message || r.error) };
  return { ok: r.status === 0, reason: r.status === 0 ? "" : "affected Pester tests failed" };
}

module.exports = { runImpactedTests, cleanGitEnv, pushedShas, onlyDeletes, checkPushedIsHead, SELECTOR_REL, TIMEOUT_MS };
