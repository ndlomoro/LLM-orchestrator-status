#!/usr/bin/env node
'use strict';

// Dispatch Suggester Hook — standalone edition
//
// UserPromptSubmit hook. Classifies the user's prompt with the pure
// dispatch-worthiness classifier and, when it looks like delegable work,
// injects a suggest-only nudge naming a configurable default CLI agent. It
// NEVER runs a CLI and NEVER rewrites the prompt — the /dispatch workflow
// stays human-in-the-loop.
//
// I/O contract: reads JSON from stdin, writes JSON to stdout, always exits 0.
// Every firing is appended to ~/.claude/hooks/orchestrator.log.
//
// To tune detection: edit the keyword lists in lib/dispatch-classifier.js.
// To change the suggested agent: set top-level "dispatch_default" in
// orchestrator-models.json.

const fs = require('fs');
const path = require('path');
const { classifyDispatch } = require('./lib/dispatch-classifier');
const {
  CLAUDE_DIR, logEvent, readStdin, emit, emitEmpty, failSafe, userPromptContext,
} = require('./lib/hook-utils');

const HOOK = 'dispatch';

// Resolve the suggested agent from the registry: prefer a valid top-level
// "dispatch_default", else the first registered model id, else 'codex'.
// Best-effort — any error yields the 'codex' fallback and still nudges.
function readDispatchDefault() {
  try {
    const p = path.join(CLAUDE_DIR, 'orchestrator-models.json');
    const reg = JSON.parse(fs.readFileSync(p, 'utf8'));
    const ids = Array.isArray(reg.models)
      ? reg.models.map(m => m && m.id).filter(Boolean)
      : [];
    if (typeof reg.dispatch_default === 'string' && ids.includes(reg.dispatch_default)) {
      return { def: reg.dispatch_default, others: ids.filter(i => i !== reg.dispatch_default) };
    }
    if (ids.length) return { def: ids[0], others: ids.slice(1) };
  } catch {
    /* fall through to default */
  }
  return { def: 'codex', others: [] };
}

async function main() {
  const raw = await readStdin();

  let parsed;
  try {
    parsed = JSON.parse(raw);
  } catch (e) {
    return failSafe(HOOK, 'parse-stdin', e);
  }

  const prompt = parsed.prompt || '';

  let c;
  try {
    c = classifyDispatch(prompt);
  } catch (e) {
    return failSafe(HOOK, 'classify', e);
  }

  if (!c.candidate) {
    logEvent(HOOK, 'suggest', 'skip', { reason: 'not-candidate' });
    return emitEmpty();
  }

  const { def, others } = readDispatchDefault();
  const pct = Math.round((c.confidence || 0) * 100);
  const top = c.reasons.slice(0, 3).join(', ');
  const alt = others.length ? `   (or: ${others.join(' · ')})` : '';
  const msg =
    `[orchestrator] → dispatch candidate (${c.fileCount} files · matched {${top}})\n` +
    `  suggested: /dispatch ${def}${alt}`;

  logEvent(HOOK, 'suggest', 'candidate', { def, conf: pct });
  return emit(userPromptContext(msg));
}

main().catch(e => failSafe(HOOK, 'main', e));
