#!/usr/bin/env node
'use strict';

// Auto-budget-check hook (UserPromptSubmit)
//
// Scans each user prompt for execution-intent keywords. If the prompt looks
// like a commit-to-work request AND the rolling 5h rate-limit is already
// consumed past a threshold, injects an advisory so the assistant sees the
// warning *before* starting the turn.
//
// Non-blocking, non-modifying. Exit 0 always. Every decision is recorded in the
// unified ~/.claude/hooks/orchestrator.log; a missing/stale session-state file
// is logged as a warning (not a silent no-op) so a dead statusline is
// diagnosable.

const fs = require('fs');
const path = require('path');
const {
  CLAUDE_DIR, logEvent, readStdin, emitEmpty, emit, failSafe, userPromptContext,
} = require('./lib/hook-utils');

const HOOK = 'auto-budget';
const STATE_FILE = path.join(CLAUDE_DIR, '.session-state.json');
const STALE_MS = 60 * 1000; // session-state should be refreshed by the statusline ~every 10s

// Execution-intent patterns. Word boundaries to reduce false positives.
const EXECUTION_PATTERNS = [
  /\bexecute\b/i,
  /\bimplement\b/i,
  /\bbuild (it|out|all|the|both|these|them)\b/i,
  /\brun all\b/i,
  /\brun through\b/i,
  /\brun everything\b/i,
  /\bdeploy\b/i,
  /\bship it\b/i,
  /\brefactor\b/i,
  /\brewrite\b/i,
  /\brework\b/i,
  /\bfor each\b/i,
  /\bgo through all\b/i,
  /\bproceed\b/i,
  /\bkick off\b/i,
  /\bmigration\b/i,
  /\bbackfill\b/i,
  /\bdo it\b/i,
  /\bgo ahead (and )?(build|run|do|execute|implement|start)\b/i,
  /\bstart (building|executing|coding|the build|the refactor)\b/i,
  /\bapply (the|all) (fix|changes|edits|patches)\b/i,
  /\bmake (all|the) (edits|changes|updates)\b/i,
];

const WARN_THRESHOLD = 40;
const HIGH_THRESHOLD = 80;

// Read 5h usage from the session-state file. Returns { usedPct, stale, missing }.
function readState() {
  let stat;
  try {
    stat = fs.statSync(STATE_FILE);
  } catch {
    return { usedPct: null, missing: true, stale: false };
  }
  const stale = Date.now() - stat.mtimeMs > STALE_MS;
  try {
    const state = JSON.parse(fs.readFileSync(STATE_FILE, 'utf8'));
    return { usedPct: state.rate_limits?.five_hour?.used_percentage, missing: false, stale };
  } catch {
    return { usedPct: null, missing: false, stale, unparseable: true };
  }
}

async function main() {
  const raw = await readStdin();

  let parsed;
  try {
    parsed = JSON.parse(raw);
  } catch (e) {
    return failSafe(HOOK, 'parse-stdin', e);
  }

  const prompt = (parsed.prompt || '').toString();
  if (prompt.length < 20) return emitEmpty();

  let matchedPattern = null;
  for (const p of EXECUTION_PATTERNS) {
    if (p.test(prompt)) { matchedPattern = p; break; }
  }
  if (!matchedPattern) return emitEmpty();

  const { usedPct, missing, stale, unparseable } = readState();

  // Surface a dead/stale statusline instead of silently skipping every prompt.
  if (missing || unparseable || stale) {
    const why = missing ? 'state-missing' : unparseable ? 'state-unparseable' : 'state-stale';
    logEvent(HOOK, 'budget', 'skip', { reason: why, note: 'statusline may not be running' });
    return emitEmpty();
  }

  if (typeof usedPct !== 'number' || usedPct < WARN_THRESHOLD) {
    logEvent(HOOK, 'budget', 'skip', { matched: matchedPattern.source, used: usedPct });
    return emitEmpty();
  }

  const pct = Math.round(usedPct);
  const matchStr = matchedPattern.source.replace(/\\b/g, '').replace(/[()\\]/g, '');
  const level = usedPct >= HIGH_THRESHOLD ? 'HIGH' : 'WARN';

  let msg;
  if (usedPct >= HIGH_THRESHOLD) {
    msg = `[auto-budget] 🚨 5h at ${pct}% — prompt matched execution pattern /${matchStr}/. A heavy turn will likely push past 100%. Before starting, run /budget-check with the task outline; if ⚠️ or ❌, surface /execute-at-reset or propose splitting the work.`;
  } else {
    msg = `[auto-budget] ⚠️ 5h at ${pct}% — prompt matched execution pattern /${matchStr}/. Consider running /budget-check before committing; one heavy execution turn commonly costs 5–15%.`;
  }

  logEvent(HOOK, 'budget', 'fire', { used: pct, level, matched: matchedPattern.source });
  return emit(userPromptContext(msg));
}

main().catch(e => failSafe(HOOK, 'main', e));
