#!/usr/bin/env node
"use strict";

// Claude Code Stop hook. After each turn, records this chat's measured context occupancy
// from the transcript (report-context, ../../../hooks/core/context-usage.js) so
// Set-TicketCtxPct.ps1 can use a real number instead of an estimate, plus the chat's running
// cost (tokens and API-rate USD, read incrementally) for the ledger. Never blocks; no output.

const { record, fromTranscript, priorCost, costFromTranscript } = require("../../../hooks/core/context-usage.js");
const { readStdin } = require("../../../hooks/core/hook-io.js");

readStdin((raw) => {
  try {
    const input = JSON.parse(raw || "{}");
    const pct = input.transcript_path ? fromTranscript(input.transcript_path) : null;
    if (pct !== null) {
      const cost = costFromTranscript(input.transcript_path, priorCost(input.session_id));
      record(input.session_id, pct, "claude-transcript", cost);
    }
  } catch {
    // best effort
  }
  process.exit(0);
});
