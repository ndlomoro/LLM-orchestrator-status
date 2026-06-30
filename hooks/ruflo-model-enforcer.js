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

// When a subagent is spawned without an explicit model, the Agent tool inherits
// the parent's tier (opus). We instead route it cheap-by-default: classify the
// task and actively pin the result, falling back to this tier when there's no
// signal. Explicit model requests keep the conservative, guard-protected policy.
const DEFAULT_REQUESTED_TIER = 'sonnet';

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
  // Did the caller pin a model, or are we routing on their behalf?
  const explicit = typeof input.model === 'string' && input.model.trim().length > 0;
  const requested = explicit ? input.model.trim() : DEFAULT_REQUESTED_TIER;

  let d;
  if (!description || description.length < 5) {
    // Can't classify a near-empty description. An explicit request is left
    // untouched; an implicit one is pinned to the cheap default.
    if (explicit) {
      logEvent(HOOK, 'classify', 'passthrough', { reason: 'short-desc', requested });
      return emitEmpty();
    }
    d = {
      action: 'PASSTHROUGH', model: requested, tier: null,
      confidence: 0, reason: 'short-desc', reasons: [],
    };
  } else {
    try {
      d = decide(description, requested);
    } catch (e) {
      return failSafe(HOOK, 'classify', e);
    }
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
  logEvent(HOOK, 'route', explicit ? d.action : 'PIN', {
    requested, chosen: d.model, conf: pct, reason: d.reason, explicit,
  });

  // Implicit request: the caller named no model, so the Agent would inherit the
  // parent's (opus). Always pin the routed tier — even on AGREE/PASSTHROUGH — so
  // the default path is cheap rather than silently opus.
  if (!explicit) {
    const updatedInput = Object.assign({}, input, { model: d.model });
    const msg = `[RuFlo] Default-routed (no model requested) -> ${d.model} (${pct}% conf · ${d.reason})`;
    return emit(preToolDecision(msg, updatedInput));
  }

  // Explicit request: respect it unless a strong signal earns a rewrite.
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
