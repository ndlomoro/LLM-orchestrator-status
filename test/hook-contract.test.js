'use strict';

// Hook I/O contract tests: spawn each hook as Claude Code would, feed it stdin,
// and assert the exact stdout shape matches the documented hook contract.
// Run: node --test  (from repo root)

const { test } = require('node:test');
const assert = require('node:assert/strict');
const { execFileSync } = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');

const HOOKS = path.join(__dirname, '..', 'hooks');

// Run a hook with the given stdin and a throwaway HOME; return parsed stdout.
function runHook(file, inputObj, opts = {}) {
  const home = fs.mkdtempSync(path.join(os.tmpdir(), 'orch-hook-'));
  fs.mkdirSync(path.join(home, '.claude', 'hooks'), { recursive: true });
  if (opts.sessionState) {
    fs.writeFileSync(
      path.join(home, '.claude', '.session-state.json'),
      JSON.stringify(opts.sessionState),
    );
  }
  const stdin = opts.raw !== undefined ? opts.raw : JSON.stringify(inputObj);
  const out = execFileSync('node', [path.join(HOOKS, file)], {
    input: stdin,
    env: { ...process.env, HOME: home, ORCHESTRATOR_DEBUG: '' },
    encoding: 'utf8',
  });
  return { out, home, parsed: out.trim() ? JSON.parse(out) : {} };
}

// ── ruflo-model-enforcer ──────────────────────────────────────────────────────
test('ruflo: REWRITE emits a valid PreToolUse decision with nested updatedInput', () => {
  const { parsed } = runHook('ruflo-model-enforcer.js', {
    tool_input: { description: 'refactor the auth module and analyze performance', model: 'haiku' },
  });
  const h = parsed.hookSpecificOutput;
  assert.ok(h, 'has hookSpecificOutput');
  assert.equal(h.hookEventName, 'PreToolUse');
  assert.equal(h.permissionDecision, 'allow');
  assert.ok(h.updatedInput, 'rewrite carries updatedInput');
  assert.equal(h.updatedInput.model, 'opus');
  assert.equal(typeof parsed.systemMessage, 'string');
});

test('ruflo: AGREE emits a decision WITHOUT updatedInput', () => {
  const { parsed } = runHook('ruflo-model-enforcer.js', {
    tool_input: { description: 'implement the create-user endpoint', model: 'sonnet' },
  });
  const h = parsed.hookSpecificOutput;
  assert.equal(h.hookEventName, 'PreToolUse');
  assert.equal(h.updatedInput, undefined, 'agree must not rewrite');
});

test('ruflo: PASSTHROUGH (no signal) emits empty object', () => {
  const { parsed } = runHook('ruflo-model-enforcer.js', {
    tool_input: { description: 'the quick brown fox jumped', model: 'opus' },
  });
  assert.deepEqual(parsed, {});
});

test('ruflo: malformed stdin degrades safely to empty object (exit 0)', () => {
  const { parsed } = runHook('ruflo-model-enforcer.js', null, { raw: 'not json{' });
  assert.deepEqual(parsed, {});
});

// ── Default-tier pinning: no model specified => actively route (cheap-by-default) ─
// When the caller omits `model`, the Agent would otherwise inherit the parent's
// (opus). The hook must actively pin the classified tier so the default path is
// cheap, not silently opus.
test('ruflo: unspecified model + no signal pins to the sonnet default', () => {
  const { parsed } = runHook('ruflo-model-enforcer.js', {
    tool_input: { description: 'the quick brown fox jumped over fences' },
  });
  const h = parsed.hookSpecificOutput;
  assert.ok(h, 'emits a decision rather than staying hands-off');
  assert.equal(h.updatedInput.model, 'sonnet');
});

test('ruflo: unspecified model upgrades to opus on a clear opus signal', () => {
  const { parsed } = runHook('ruflo-model-enforcer.js', {
    tool_input: { description: 'architect a multi-tenant security model and analyze the tradeoffs' },
  });
  assert.equal(parsed.hookSpecificOutput.updatedInput.model, 'opus');
});

test('ruflo: unspecified model downgrades to haiku on a strong cheap signal', () => {
  const { parsed } = runHook('ruflo-model-enforcer.js', {
    tool_input: { description: 'find and list the config files' },
  });
  assert.equal(parsed.hookSpecificOutput.updatedInput.model, 'haiku');
});

test('ruflo: unspecified model + short description still pins the sonnet default', () => {
  const { parsed } = runHook('ruflo-model-enforcer.js', {
    tool_input: { description: 'go' },
  });
  assert.equal(parsed.hookSpecificOutput.updatedInput.model, 'sonnet');
});

// ── auto-budget-check ─────────────────────────────────────────────────────────
test('auto-budget: fires with UserPromptSubmit contract when over threshold', () => {
  const { parsed } = runHook(
    'auto-budget-check.js',
    { prompt: 'please go ahead and implement the whole feature now' },
    { sessionState: { rate_limits: { five_hour: { used_percentage: 85 } } } },
  );
  assert.equal(typeof parsed.systemMessage, 'string');
  assert.equal(parsed.hookSpecificOutput.hookEventName, 'UserPromptSubmit');
  assert.match(parsed.systemMessage, /auto-budget/);
});

test('auto-budget: no execution keyword => empty object', () => {
  const { parsed } = runHook(
    'auto-budget-check.js',
    { prompt: 'what does this function return when given a null argument?' },
    { sessionState: { rate_limits: { five_hour: { used_percentage: 99 } } } },
  );
  assert.deepEqual(parsed, {});
});

test('auto-budget: missing session-state logs but does not throw (empty object)', () => {
  const { parsed, home } = runHook('auto-budget-check.js', {
    prompt: 'go ahead and implement the migration now please',
  });
  assert.deepEqual(parsed, {});
  const log = fs.readFileSync(path.join(home, '.claude', 'hooks', 'orchestrator.log'), 'utf8');
  assert.match(log, /state-missing/);
});

// ── weekly-maintenance ────────────────────────────────────────────────────────
test('weekly-maintenance: emits empty object and never throws', () => {
  const { parsed } = runHook('weekly-maintenance.js', {});
  assert.deepEqual(parsed, {});
});

// ── dispatch-suggester ────────────────────────────────────────────────────────
test('dispatch-suggester: candidate prompt injects a /dispatch nudge', () => {
  const { parsed } = runHook('dispatch-suggester.js', {
    prompt: 'convert src/a.js src/b.js src/c.js to esm modules',
  });
  assert.equal(typeof parsed.systemMessage, 'string');
  const h = parsed.hookSpecificOutput;
  assert.equal(h.hookEventName, 'UserPromptSubmit');
  assert.match(h.additionalContext, /\/dispatch/);
});

test('dispatch-suggester: non-candidate prompt emits empty object', () => {
  const { parsed } = runHook('dispatch-suggester.js', {
    prompt: 'why is the build so slow lately?',
  });
  assert.deepEqual(parsed, {});
});

test('dispatch-suggester: malformed stdin degrades safely to empty object', () => {
  const { parsed } = runHook('dispatch-suggester.js', null, { raw: 'not json{' });
  assert.deepEqual(parsed, {});
});
