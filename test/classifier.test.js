'use strict';

// Golden-table tests for the routing classifier.
// Run: node --test  (from repo root)

const { test } = require('node:test');
const assert = require('node:assert/strict');
const { classify, decide, normalizeTier } = require('../hooks/lib/classifier');

// ── classify(): description -> expected tier ──────────────────────────────────
const GOLDEN = [
  // Substring traps that must NOT misfire (the whole point of word-boundary match).
  ['add address validation to the form', 'sonnet'], // "add" must not match inside "address"
  ['resort the list of files', 'haiku'],            // "sort" must not match inside "resort"; "list" wins
  ['explain the plan for the launch', 'opus'],       // opus: explain, plan

  // Clear single-tier signals.
  ['find the database config file', 'haiku'],
  ['implement the new create-user endpoint', 'sonnet'],
  ['debug the deadlock and find the root cause', 'opus'],
  ['architect a multi-tenant security model', 'opus'],
  ['rename the variable and format the file', 'haiku'],

  // Plurals should still match (\bKW s?\b).
  ['fix bugs in the parser', 'sonnet'],             // "fix bug" + plural
  ['analyze race conditions', 'opus'],
];

for (const [desc, expected] of GOLDEN) {
  test(`classify: "${desc}" -> ${expected}`, () => {
    const r = classify(desc);
    assert.equal(r.tier, expected, `reasons=${JSON.stringify(r.reasons)}`);
  });
}

test('classify: no signal returns null tier and zero confidence', () => {
  const r = classify('the quick brown fox jumped over fences');
  assert.equal(r.tier, null);
  assert.equal(r.confidence, 0);
});

test('classify: empty / nullish input is safe', () => {
  assert.equal(classify('').tier, null);
  assert.equal(classify(null).tier, null);
  assert.equal(classify(undefined).tier, null);
});

// ── Length tiebreaker (not an additive opus vote) ─────────────────────────────
test('length breaks an exact tie toward the higher tier when long', () => {
  // One haiku hit ("list") and one opus hit ("plan") => tie at 1 each.
  const short = 'list the plan';
  const long = 'list the plan ' + 'x'.repeat(250);
  assert.equal(classify(short).tier, 'haiku', 'short tie leans low');
  assert.equal(classify(long).tier, 'opus', 'long tie leans high');
});

// ── normalizeTier() ───────────────────────────────────────────────────────────
test('normalizeTier maps full model ids to tiers', () => {
  assert.equal(normalizeTier('claude-opus-4-8'), 'opus');
  assert.equal(normalizeTier('claude-sonnet-4-6'), 'sonnet');
  assert.equal(normalizeTier('claude-haiku-4-5'), 'haiku');
  assert.equal(normalizeTier('gpt-5'), null);
  assert.equal(normalizeTier(''), null);
  assert.equal(normalizeTier(null), null);
});

// ── decide(): downgrade guard ─────────────────────────────────────────────────
test('decide: refuses to downgrade opus on a single weak hit', () => {
  // "add" is one sonnet hit; requested opus. Single hit must not demote.
  const d = decide('add a field', 'opus');
  assert.equal(d.action, 'PASSTHROUGH');
  assert.equal(d.reason, 'downgrade-guard');
  assert.equal(d.model, 'opus');
});

test('decide: allows downgrade when confidence high AND >=2 hits', () => {
  // Two haiku hits ("find", "list"), requested opus.
  const d = decide('find and list the files', 'opus');
  assert.equal(d.action, 'REWRITE');
  assert.equal(d.model, 'haiku');
  assert.equal(d.reason, 'downgrade-allowed');
});

test('decide: upgrades freely (low bar)', () => {
  const d = decide('debug the crash', 'haiku');
  assert.equal(d.action, 'REWRITE');
  assert.equal(d.model, 'opus');
  assert.equal(d.reason, 'upgrade');
});

test('decide: agrees when requested tier already matches', () => {
  const d = decide('implement the endpoint', 'sonnet');
  assert.equal(d.action, 'AGREE');
  assert.equal(d.model, 'sonnet');
});

test('decide: passthrough on no signal', () => {
  const d = decide('the quick brown fox', 'opus');
  assert.equal(d.action, 'PASSTHROUGH');
  assert.equal(d.reason, 'no-signal');
});

test('decide: never touches an unmapped requested model', () => {
  const d = decide('debug the crash', 'gpt-5');
  assert.equal(d.action, 'PASSTHROUGH');
  assert.equal(d.reason, 'unknown-requested-model');
  assert.equal(d.model, 'gpt-5');
});
