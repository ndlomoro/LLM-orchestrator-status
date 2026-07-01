# Auto-dispatch Suggester Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add a `UserPromptSubmit` hook that detects dispatch-worthy prompts and injects a suggest-only nudge naming a configurable default CLI agent — no CLI ever auto-runs.

**Architecture:** Mirror the existing tier-router split: a pure, no-I/O classifier (`hooks/lib/dispatch-classifier.js`) decides "is this delegable work", and a thin hook (`hooks/dispatch-suggester.js`) turns a positive verdict into an injected nudge via the shared `hook-utils.js` helpers. A new top-level `dispatch_default` key in `orchestrator-models.json` picks the suggested agent. Install/doctor/example-settings learn about the new hook.

**Tech Stack:** Node.js (CommonJS, no deps), `node:test`, bash (`install.sh`, `check-install.sh`, `test/shell-tests.sh`), `jq`, Python 3 (registry validator — unchanged).

## Global Constraints

- Hooks read JSON from stdin, write JSON to stdout, and **always exit 0** — a hook error never blocks a turn.
- Every outcome is logged to `~/.claude/hooks/orchestrator.log` via `logEvent`.
- Fail-safe-but-loud: parse/classify errors go through `failSafe(...)` → inert `{}`.
- No new runtime dependencies. Classifier is pure (no `fs`, no network).
- Honor `CLAUDE_CONFIG_DIR` for all path resolution (use `CLAUDE_DIR` exported by `hook-utils.js`).
- Word-boundary matching (`\bKW\b`, case-insensitive) for single words; substring for multi-word phrases. Reuse the `escapeRegex` approach from `hooks/lib/classifier.js`.
- Run the full suite with `npm test` (`node --test && bash test/shell-tests.sh`); it must stay green.
- Live hook files under `~/.claude/hooks/` are symlinks into this repo — editing the repo file is editing the live hook.

---

### Task 1: Dispatch classifier (pure module)

**Files:**
- Create: `hooks/lib/dispatch-classifier.js`
- Test: `test/dispatch-classifier.test.js`

**Interfaces:**
- Consumes: nothing (pure, standalone).
- Produces:
  - `classifyDispatch(prompt: string) -> { candidate: boolean, confidence: number, reasons: string[], fileCount: number }`
  - Exports `FIRE_VERBS`, `STRUCTURAL_PHRASES`, `SUPPRESS` arrays for test/tuning visibility.

- [ ] **Step 1: Write the failing tests**

Create `test/dispatch-classifier.test.js`:

```js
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
```

- [ ] **Step 2: Run the tests to verify they fail**

Run: `cd ~/Documents/Develop/LLM-orchestrator-status && node --test test/dispatch-classifier.test.js`
Expected: FAIL — `Cannot find module '../hooks/lib/dispatch-classifier'`.

- [ ] **Step 3: Write the classifier**

Create `hooks/lib/dispatch-classifier.js`:

```js
'use strict';

// Dispatch-worthiness classifier — pure, dependency-free, no I/O.
//
//   classifyDispatch(prompt) -> { candidate, confidence, reasons, fileCount }
//
// A prompt is a dispatch candidate when it has a delegable-work verb AND a
// structural signal (multiple files / an explicit collection / a numeric
// multiplicity) AND no suppressing term (exploratory / conversational work
// Claude should keep inline). Mirrors the style of ./classifier.js.

const FIRE_VERBS = [
  'port', 'convert', 'migrate', 'scaffold', 'generate', 'rewrite',
  'translate', 'bulk', 'boilerplate', 'transcribe', 'reformat',
];

const STRUCTURAL_PHRASES = [
  'these files', 'each of', 'all the', 'across the', 'every file',
  'the following files',
];

const SUPPRESS = [
  'why', 'debug', 'investigate', 'design', 'explain',
  'figure out', 'help me', 'should i', 'what is', 'how do',
];

// "3 utils", "12 files" — a numeral >= 2 immediately before a word.
const MULTIPLICITY = /\b(?:[2-9]|\d{2,})\s+\w+/;

function escapeRegex(s) {
  return s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

function hasWord(text, kw) {
  return new RegExp('\\b' + escapeRegex(kw) + '\\b', 'i').test(text);
}

function hasPhrase(text, phrase) {
  return text.toLowerCase().includes(phrase);
}

// Count whitespace tokens that look like a file path: contain a '/' or end in
// a short extension. Trailing/leading punctuation is stripped first.
function countFilePaths(text) {
  let n = 0;
  for (const tok of String(text).split(/\s+/)) {
    const clean = tok.replace(/^['"(<]+/, '').replace(/[,;:'")>]+$/, '');
    if (!clean) continue;
    if (clean.includes('/') || /[\w.-]+\.[a-z0-9]{1,5}$/i.test(clean)) n++;
  }
  return n;
}

function classifyDispatch(prompt) {
  const text = String(prompt == null ? '' : prompt);
  const reasons = [];

  const fireHits = FIRE_VERBS.filter(v => hasWord(text, v));
  fireHits.forEach(v => reasons.push('verb:' + v));

  const fileCount = countFilePaths(text);
  if (fileCount >= 2) reasons.push('files:' + fileCount);

  const phraseHits = STRUCTURAL_PHRASES.filter(p => hasPhrase(text, p));
  phraseHits.forEach(p => reasons.push('phrase:' + p));

  const multiplicity = MULTIPLICITY.test(text);
  if (multiplicity) reasons.push('count:multiple');

  const suppressHits = SUPPRESS.filter(s =>
    s.includes(' ') ? hasPhrase(text, s) : hasWord(text, s));
  suppressHits.forEach(s => reasons.push('suppress:' + s));

  const hasFire = fireHits.length > 0;
  const hasStructural = fileCount >= 2 || phraseHits.length > 0 || multiplicity;
  const hasSuppress = suppressHits.length > 0;

  const candidate = hasFire && hasStructural && !hasSuppress;

  const pos = fireHits.length + phraseHits.length +
    (fileCount >= 2 ? 1 : 0) + (multiplicity ? 1 : 0);
  const confidence = candidate
    ? Math.min(0.95, 0.5 + (pos / (pos + suppressHits.length + 1)) * 0.5)
    : 0;

  return { candidate, confidence, reasons, fileCount };
}

module.exports = { classifyDispatch, FIRE_VERBS, STRUCTURAL_PHRASES, SUPPRESS };
```

- [ ] **Step 4: Run the tests to verify they pass**

Run: `node --test test/dispatch-classifier.test.js`
Expected: PASS — all cases green.

- [ ] **Step 5: Commit**

```bash
git add hooks/lib/dispatch-classifier.js test/dispatch-classifier.test.js
git commit -m "orchestrator: pure dispatch-worthiness classifier

Co-Authored-By: Claude Opus 4.8 (1M context) <noreply@anthropic.com>"
```

---

### Task 2: Dispatch-suggester hook

**Files:**
- Create: `hooks/dispatch-suggester.js`
- Test: `test/hook-contract.test.js:65` (append after the ruflo contract tests)

**Interfaces:**
- Consumes: `classifyDispatch` from Task 1; `readStdin`, `logEvent`, `emit`, `emitEmpty`, `failSafe`, `userPromptContext`, `CLAUDE_DIR` from `hooks/lib/hook-utils.js`.
- Produces: an executable hook. On a candidate → `{ systemMessage, hookSpecificOutput:{ hookEventName:'UserPromptSubmit', additionalContext } }` where `additionalContext` contains the string `/dispatch`. Otherwise → `{}`.

- [ ] **Step 1: Write the failing contract tests**

Append to `test/hook-contract.test.js` immediately after the block ending at the "malformed stdin degrades safely" ruflo test (around line 68):

```js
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
```

- [ ] **Step 2: Run the tests to verify they fail**

Run: `node --test test/hook-contract.test.js`
Expected: FAIL — spawning `dispatch-suggester.js` errors because the file does not exist (`execFileSync` throws / non-zero).

- [ ] **Step 3: Write the hook**

Create `hooks/dispatch-suggester.js`:

```js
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
```

- [ ] **Step 4: Run the tests to verify they pass**

Run: `node --test test/hook-contract.test.js`
Expected: PASS — the 3 new dispatch-suggester tests plus all existing ruflo/auto-budget/weekly tests are green.

- [ ] **Step 5: Commit**

```bash
git add hooks/dispatch-suggester.js test/hook-contract.test.js
git commit -m "orchestrator: dispatch-suggester UserPromptSubmit hook

Co-Authored-By: Claude Opus 4.8 (1M context) <noreply@anthropic.com>"
```

---

### Task 3: Wire it in — registry key, install, doctor, example settings

**Files:**
- Modify: `orchestrator-models.json` (add top-level `dispatch_default`)
- Modify: `install.sh:53-90` (component metadata) and `install.sh:452-464` (`build_hook_specs`)
- Modify: `examples/settings.json` (add to `UserPromptSubmit` array)
- Modify: `scripts/check-install.sh:114-117` (doctor hook check) and `scripts/check-install.sh:127-130` (lib-present check)

**Interfaces:**
- Consumes: the hook + classifier files from Tasks 1–2 must exist at `hooks/dispatch-suggester.js` and `hooks/lib/dispatch-classifier.js`.
- Produces: a fresh `./install.sh` run that registers the hook under `UserPromptSubmit`, and a `check-install.sh` that verifies it. No new interface for later tasks.

- [ ] **Step 1: Add the registry default key**

Edit `orchestrator-models.json` — add a top-level `dispatch_default` sibling to `models` (validator ignores unknown top-level keys, confirmed):

```json
{
  "version": 1,
  "dispatch_default": "codex",
  "models": [
```

(Insert the `"dispatch_default": "codex",` line right after `"version": 1,`. Leave the `models` array untouched.)

- [ ] **Step 2: Verify the registry still validates**

Run: `python3 scripts/lib/validate-registry.py orchestrator-models.json && echo OK`
Expected: prints `OK` (exit 0) — the new key is ignored by the validator.

- [ ] **Step 3: Register the hook in the example settings template**

Edit `examples/settings.json` — add the suggester to the existing `UserPromptSubmit` array so it sits alongside `auto-budget-check.js`:

```json
    "UserPromptSubmit": [
      {
        "hooks": [
          {
            "type": "command",
            "command": "node ~/.claude/hooks/auto-budget-check.js"
          },
          {
            "type": "command",
            "command": "node ~/.claude/hooks/dispatch-suggester.js"
          }
        ]
      }
    ],
```

- [ ] **Step 4: Register the hook in install.sh**

`install.sh` gates each hook on a component flag. Add the suggester to the Budget-check component's file list (it is the other `UserPromptSubmit` hook) so it installs and registers together.

4a. Extend the component's installed files — edit `install.sh:69`:

```bash
COMP_FILES_2="commands/budget-check.md:commands/budget-check.md hooks/auto-budget-check.js:hooks/auto-budget-check.js hooks/dispatch-suggester.js:hooks/dispatch-suggester.js hooks/lib/dispatch-classifier.js:hooks/lib/dispatch-classifier.js"
```

4b. Register it under `UserPromptSubmit` — add a line in `build_hook_specs` right after `install.sh:460`:

```bash
  [ "${INSTALL_2:-0}" -eq 1 ] && _add "UserPromptSubmit" "" "node $CLAUDE_DIR/hooks/dispatch-suggester.js" "dispatch-suggester.js"
```

- [ ] **Step 5: Teach the doctor to check the new hook**

5a. Add a hook-registration check — insert after `scripts/check-install.sh:115`:

```bash
  check_hook "dispatch-suggester.js"    "UserPromptSubmit" ""
```

5b. Add a classifier-lib presence check — insert after the `classifier.js` block ending at `scripts/check-install.sh:130`, inside the `if [ "$ANY_HOOK" -eq 1 ]` block:

```bash
  if [ -e "$CLAUDE_DIR/hooks/dispatch-suggester.js" ]; then
    [ -e "$CLAUDE_DIR/hooks/lib/dispatch-classifier.js" ] && ok "hooks/lib/dispatch-classifier.js present" \
      || fail "hooks/lib/dispatch-classifier.js missing — dispatch-suggester will crash on require()"
  fi
```

- [ ] **Step 6: Run the full suite**

Run: `npm test`
Expected: `node --test` all green (incl. Tasks 1–2), and `bash test/shell-tests.sh` ends with `N passed, 0 failed`. If shell-tests drives a fresh install and asserts a fixed registration set, confirm the new `dispatch-suggester.js registered under UserPromptSubmit` ✓ appears and the doctor still exits 0; adjust the shell-test's expected-registration list if it enumerates hooks explicitly.

- [ ] **Step 7: Install live and smoke-test end-to-end**

```bash
./install.sh
echo '{"prompt":"convert src/a.js src/b.js src/c.js to esm"}' | node ~/.claude/hooks/dispatch-suggester.js
echo '{"prompt":"why is the build slow"}' | node ~/.claude/hooks/dispatch-suggester.js
~/.claude/scripts/check-install.sh
```

Expected: first echo prints a JSON object whose `additionalContext` contains `suggested: /dispatch codex`; second echo prints `{}`; the doctor prints `✓ dispatch-suggester.js registered under UserPromptSubmit` and exits 0.

- [ ] **Step 8: Commit**

```bash
git add orchestrator-models.json examples/settings.json install.sh scripts/check-install.sh
git commit -m "orchestrator: register dispatch-suggester + dispatch_default registry key

Co-Authored-By: Claude Opus 4.8 (1M context) <noreply@anthropic.com>"
```

---

## Self-Review

**1. Spec coverage:**
- Behavior "suggest, user confirms" → Task 2 hook injects a nudge, never runs a CLI. ✓
- Heuristic classifier (FIRE/STRUCTURAL/SUPPRESS) → Task 1. ✓
- Single configurable default agent → `dispatch_default` key (Task 3 Step 1) + `readDispatchDefault()` (Task 2). ✓
- `hooks/lib/dispatch-classifier.js` pure/no-I/O → Task 1 (no `fs`/`require` of I/O). ✓
- `hooks/dispatch-suggester.js` contract + logging → Task 2. ✓
- Registry `dispatch_default` + validator still passes → Task 3 Steps 1–2. ✓
- Registration in settings/install/example → Task 3 Steps 3–4. ✓
- Doctor check → Task 3 Step 5. ✓
- Coexists with auto-budget-check → Task 3 Step 3 keeps both in the array; Task 2 tests both remain green. ✓
- Error handling (malformed/no-signal/registry-unreadable) → Task 2 hook + contract test; `readDispatchDefault` try/catch. ✓
- Tests: classifier golden table + hook contract + shell suite → Tasks 1, 2, 3 Step 6. ✓
- "redesign" word-boundary behavior asserted → Task 1 Step 1 golden test. ✓
- Out of scope (no mapping, no auto-run, no marker syntax) → nothing in the plan adds them. ✓

**2. Placeholder scan:** No TBD/TODO. All code steps show complete code; all commands show expected output. Step 6's conditional ("adjust if the shell-test enumerates hooks") names the exact action, not a vague one.

**3. Type consistency:** `classifyDispatch` returns `{ candidate, confidence, reasons, fileCount }` in Task 1 and is consumed with exactly those fields in Task 2 (`c.candidate`, `c.confidence`, `c.reasons`, `c.fileCount`). `readDispatchDefault()` returns `{ def, others }`, used as `{ def, others }` in `main()`. `userPromptContext(msg)` matches the helper signature in `hook-utils.js`. Hook basename `dispatch-suggester.js` is identical across install (Step 4b), doctor (Step 5a), and tests. ✓
