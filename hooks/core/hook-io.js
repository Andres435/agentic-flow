"use strict";

/**
 * Plumbing every adapter hook shares. Each hook reads one JSON event from stdin; this
 * collects the raw text and hands it over on end. The hook still parses it and owns its
 * fail-open path and output shape, because those differ per IDE.
 */

function readStdin(onEnd) {
  let raw = "";
  process.stdin.setEncoding("utf8");
  process.stdin.on("data", (chunk) => {
    raw += chunk;
  });
  process.stdin.on("end", () => onEnd(raw));
}

/** The first WI<digits> in the given strings (empty ones skipped), as "WI1234", or null. */
function ticketFrom(values) {
  const haystack = (Array.isArray(values) ? values : []).filter(Boolean).join(" ");
  const match = haystack.match(/\bWI(\d{4,})\b/i);
  return match ? "WI" + match[1] : null;
}

module.exports = { readStdin, ticketFrom };
