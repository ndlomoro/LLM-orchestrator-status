#!/usr/bin/env node
'use strict';

// Weekly maintenance (SessionStart hook)
// Runs lightweight housekeeping on a 7-day cadence:
//   1. Rotate dispatch logs older than 30 days (prevents ~/.claude/logs/ growth)
//   2. Refresh the Gemini model cache (catches preview model rotations early)
//
// Tasks fire in the background (`child.unref()`) so session startup is never
// blocked. A marker file records the last run; if <7 days old, it's a no-op.
//
// Exit 0 always — maintenance must never block session start. Best-effort, but
// NOT silent: a missing script or spawn failure is recorded in the unified
// ~/.claude/hooks/orchestrator.log so it's diagnosable.

const { spawn } = require('child_process');
const fs = require('fs');
const path = require('path');
const { HOME, logEvent, readStdin } = require('./lib/hook-utils');

const HOOK = 'weekly-maintenance';
const MARKER = path.join(HOME, '.claude/.weekly-maintenance-last-run');
const SEVEN_DAYS_MS = 7 * 24 * 60 * 60 * 1000;

function isStale() {
  try {
    const stat = fs.statSync(MARKER);
    return Date.now() - stat.mtimeMs > SEVEN_DAYS_MS;
  } catch {
    return true; // marker missing → first run
  }
}

function fireBackground(scriptPath, args) {
  const name = path.basename(scriptPath);
  if (!fs.existsSync(scriptPath)) {
    logEvent(HOOK, 'spawn', 'skip', { script: name, reason: 'not-installed' });
    return;
  }
  try {
    const child = spawn(scriptPath, args, { stdio: 'ignore', detached: true });
    child.on('error', err => logEvent(HOOK, 'spawn', 'error', { script: name, error: err.message }));
    child.unref();
    logEvent(HOOK, 'spawn', 'launched', { script: name });
  } catch (err) {
    logEvent(HOOK, 'spawn', 'error', { script: name, error: err.message });
  }
}

async function main() {
  await readStdin(); // SessionStart contract: drain stdin before responding

  if (isStale()) {
    logEvent(HOOK, 'run', 'start');
    fireBackground(path.join(HOME, '.claude/scripts/rotate-logs.sh'), ['--quiet']);
    fireBackground(path.join(HOME, '.claude/scripts/gemini-refresh-model-cache.sh'), ['--quiet']);
    try {
      fs.writeFileSync(MARKER, new Date().toISOString() + '\n');
    } catch (err) {
      logEvent(HOOK, 'marker', 'error', { error: err.message });
    }
  }

  process.stdout.write('{}');
  process.exit(0);
}

main().catch(() => { process.stdout.write('{}'); process.exit(0); });
