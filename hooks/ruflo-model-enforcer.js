#!/usr/bin/env node
'use strict';

// RuFlo Model Enforcer Hook — standalone edition
//
// PreToolUse hook (matcher: Agent). Routes each Agent task to haiku / sonnet /
// opus using the pure classifier in lib/classifier.js — no external `ruflo`
// CLI, no network calls.
//
// I/O contract: reads JSON from stdin, writes JSON to stdout, always exits 0.
// Routing decisions are recorded as JSON in ~/.claude/hooks/ruflo-last-route.txt
// (read by /why-routed) and every firing is appended to the unified
// ~/.claude/hooks/orchestrator.log.
//
// To tune routing: edit the keyword lists / thresholds in lib/classifier.js.

const fs = require('fs');
const path = require('path');
const { decide } = require('./lib/classifier');
const {
  HOOKS_DIR, logEvent, readStdin, emit, emitEmpty, failSafe, preToolDecision,
} = require('./lib/hook-utils');

const HOOK = 'ruflo';
const LAST_ROUTE_FILE = path.join(HOOKS_DIR, 'ruflo-last-route.txt');

function writeLastRoute(record) {
  try {
    fs.mkdirSync(HOOKS_DIR, { recursive: true });
    fs.writeFileSync(LAST_ROUTE_FILE, JSON.stringify(record, null, 2) + '\n');
  } catch {
    /* best effort */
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

  const input = parsed.tool_input || {};
  const description = input.description || '';
  const requested = input.model || 'opus';

  if (!description || description.length < 5) {
    logEvent(HOOK, 'classify', 'passthrough', { reason: 'short-desc', requested });
    return emitEmpty();
  }

  let d;
  try {
    d = decide(description, requested);
  } catch (e) {
    return failSafe(HOOK, 'classify', e);
  }

  const pct = Math.round((d.confidence || 0) * 100);
  const record = {
    timestamp: new Date().toISOString(),
    action: d.action,
    requested,
    chosen: d.model,
    tier: d.tier,
    confidence: d.confidence,
    reason: d.reason,
    reasons: d.reasons || [],
    description: description.slice(0, 200),
  };
  writeLastRoute(record);
  logEvent(HOOK, 'route', d.action, {
    requested, chosen: d.model, conf: pct, reason: d.reason,
  });

  if (d.action === 'PASSTHROUGH') {
    return emitEmpty();
  }

  if (d.action === 'AGREE') {
    const msg = `[RuFlo] Confirmed ${requested} (${pct}% conf · ${d.reason})`;
    return emit(preToolDecision(msg));
  }

  // REWRITE
  const updatedInput = Object.assign({}, input, { model: d.model });
  const msg = `[RuFlo] Auto-routed ${requested} -> ${d.model} (${pct}% conf · ${d.reason})`;
  return emit(preToolDecision(msg, updatedInput));
}

main().catch(e => failSafe(HOOK, 'main', e));
