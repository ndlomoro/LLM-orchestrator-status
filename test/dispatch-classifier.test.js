'use strict';

// Golden-table tests for the dispatch-worthiness classifier.
// Run: node --test test/dispatch-classifier.test.js

const { test } = require('node:test');
const assert = require('node:assert/strict');
const { classifyDispatch } = require('../hooks/lib/dispatch-classifier');

// Candidates: a fire verb + a structural signal + no suppress term.
const CANDIDATES = [
  'port these 3 utils to typescript',                 // verb + multiplicity ("3 utils")
  'convert src/a.js src/b.js src/c.js to esm',        // verb + >=2 file paths
  'scaffold a component for each of the routes',      // verb + phrase "each of"
  'rewrite the following files as async handlers',    // verb + phrase "the following files"
  'migrate all the models to the new base class',     // verb + phrase "all the"
];

// Non-candidates: suppressed, or missing a fire verb, or missing structure.
const NON_CANDIDATES = [
  'why is the build slow',                            // suppress: why
  'debug the deadlock in the worker pool',            // suppress: debug
  'design a caching layer for the api',               // suppress: design
  'add a field to the form',                          // no fire verb
  'convert this',                                     // verb but no structural signal
  'help me figure out the migrate path',              // suppress: help me / figure out
];

for (const p of CANDIDATES) {
  test(`candidate: "${p}"`, () => {
    const r = classifyDispatch(p);
    assert.equal(r.candidate, true, `reasons=${JSON.stringify(r.reasons)}`);
    assert.ok(r.confidence >= 0.5, `confidence=${r.confidence}`);
  });
}

for (const p of NON_CANDIDATES) {
  test(`non-candidate: "${p}"`, () => {
    const r = classifyDispatch(p);
    assert.equal(r.candidate, false, `reasons=${JSON.stringify(r.reasons)}`);
  });
}

test('substring trap: "import the module" does not fire on "port"', () => {
  assert.equal(classifyDispatch('import the module into src/x.js and src/y.js').candidate, false);
});

test('word-boundary: "redesign the layout across the app" is not suppressed by "design"', () => {
  // \bdesign\b has no boundary inside "redesign", so "design" must not suppress.
  // "redesign" is not a fire verb, so this is a non-candidate for lack of a fire verb,
  // NOT because of suppression — assert the suppress reason is absent.
  const r = classifyDispatch('redesign the layout across the app');
  assert.ok(!r.reasons.some(x => x.startsWith('suppress:')), `reasons=${JSON.stringify(r.reasons)}`);
});

test('empty / nullish input is safe', () => {
  for (const v of ['', null, undefined]) {
    const r = classifyDispatch(v);
    assert.equal(r.candidate, false);
    assert.equal(r.confidence, 0);
    assert.equal(r.fileCount, 0);
  }
});

test('fileCount counts path-like tokens', () => {
  assert.equal(classifyDispatch('convert a.js b.ts c.py').fileCount, 3);
});
