'use strict';

// Shared hook utilities: stdin reading, a typed output contract, a unified
// structured log, and a fail-safe-but-loud error path.
//
// Every hook in this project should emit through here so the stdout shape is
// guaranteed to match Claude Code's documented hook contract, and so failures
// leave a trace instead of vanishing.
//
// Fail-loud: set ORCHESTRATOR_DEBUG=1 (or RUFLO_DEBUG=1) to also print swallowed
// errors to stderr (visible in the hook transcript). The default stays exit-0
// safe so a hook error never blocks a turn — but the signal is never lost,
// because every outcome is written to ~/.claude/hooks/orchestrator.log.

const fs = require('fs');
const path = require('path');

const HOME = process.env.HOME || '/tmp';
// Honor CLAUDE_CONFIG_DIR so a second account (e.g. claude-blu, which runs with
// CLAUDE_CONFIG_DIR=~/.claude-blu) gets a fully isolated orchestrator. Defaults
// to ~/.claude. Exported so individual hooks resolve their paths from one place.
const CLAUDE_DIR = process.env.CLAUDE_CONFIG_DIR || path.join(HOME, '.claude');
const HOOKS_DIR = path.join(CLAUDE_DIR, 'hooks');
const UNIFIED_LOG = path.join(HOOKS_DIR, 'orchestrator.log');
const DEBUG = !!(process.env.ORCHESTRATOR_DEBUG || process.env.RUFLO_DEBUG);

function ts() { return new Date().toISOString(); }

function fmtVal(v) {
  if (v == null) return '';
  let s = typeof v === 'object' ? JSON.stringify(v) : String(v);
  s = s.replace(/[\r\n]+/g, ' ');
  return s.length > 120 ? s.slice(0, 117) + '...' : s;
}

// Structured line: `timestamp | hook | event | outcome | k=v k=v`
function logEvent(hook, event, outcome, extra) {
  let line = `${ts()} | ${hook} | ${event} | ${outcome}`;
  if (extra && typeof extra === 'object') {
    const kv = Object.entries(extra)
      .filter(([, v]) => v !== undefined && v !== null && v !== '')
      .map(([k, v]) => `${k}=${fmtVal(v)}`)
      .join(' ');
    if (kv) line += ` | ${kv}`;
  }
  try {
    fs.mkdirSync(HOOKS_DIR, { recursive: true });
    fs.appendFileSync(UNIFIED_LOG, line + '\n');
  } catch {
    /* logging must never throw */
  }
}

function readStdin() {
  return new Promise(resolve => {
    let raw = '';
    process.stdin.setEncoding('utf8');
    process.stdin.on('data', c => { raw += c; });
    process.stdin.on('end', () => resolve(raw));
    process.stdin.on('error', () => resolve(raw));
  });
}

function emit(output) {
  process.stdout.write(JSON.stringify(output || {}));
  process.exit(0);
}

function emitEmpty() { emit({}); }

// Safe-but-loud: log the swallowed error (and print to stderr under debug),
// then emit the inert empty object so the turn proceeds unblocked.
function failSafe(hook, context, err) {
  logEvent(hook, context, 'swallowed-error', { error: err && err.message ? err.message : String(err) });
  if (DEBUG) {
    process.stderr.write(`[${hook}] ${context}: ${(err && err.stack) || err}\n`);
  }
  emitEmpty();
}

// Build a PreToolUse decision object. Pass `updatedInput` to rewrite the tool
// input; omit it to allow-through with a surfaced message.
function preToolDecision(message, updatedInput) {
  const hookSpecificOutput = {
    hookEventName: 'PreToolUse',
    permissionDecision: 'allow',
    permissionDecisionReason: message,
    additionalContext: message,
  };
  if (updatedInput) hookSpecificOutput.updatedInput = updatedInput;
  return { systemMessage: message, hookSpecificOutput };
}

// Build a UserPromptSubmit context-injection object.
function userPromptContext(message) {
  return {
    systemMessage: message,
    hookSpecificOutput: {
      hookEventName: 'UserPromptSubmit',
      additionalContext: message,
    },
  };
}

module.exports = {
  HOME,
  CLAUDE_DIR,
  HOOKS_DIR,
  UNIFIED_LOG,
  DEBUG,
  logEvent,
  readStdin,
  emit,
  emitEmpty,
  failSafe,
  preToolDecision,
  userPromptContext,
};
