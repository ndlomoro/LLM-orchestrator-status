# Auto-dispatch suggester — design

**Date:** 2026-07-01
**Status:** approved, pre-implementation
**Related:** `2026-06-20-dispatch-any-cli-agent-design.md` (the manual `/dispatch` workflow this builds on)

## Problem

The orchestrator can dispatch a task to any registered CLI agent (codex, gemini/antigravity,
hermes, copilot) via the `/dispatch` slash command, but nothing detects a dispatch-worthy
prompt automatically. The user must remember to type `/dispatch` themselves. Delegable
mechanical work (porting, bulk edits, scaffolding) therefore often runs inline on Claude when
it could be farmed out.

## Constraint that shapes the design

`/dispatch` is deliberately **not** fire-and-forget. Its value is the steps Claude performs:
read the referenced files, write a real spec to `/tmp`, run the CLI via
`scripts/llm-dispatch.sh`, smoke-test the output, fix small bugs, report. A hook that shelled
out to `codex exec` directly would skip all of that and produce thin, unverified code.
Mechanically, a `UserPromptSubmit` hook also cannot hand the turn to another CLI and return
its answer — it can only inject context or block.

Therefore "auto-dispatch" means **detect and suggest**, not auto-execute. The hook surfaces a
nudge; Claude (with the user's confirmation) runs the real workflow.

## Decisions (from brainstorming)

1. **Behavior:** suggest, user confirms. No CLI auto-runs.
2. **Trigger:** a pure heuristic keyword + structure classifier (no marker syntax, no `@codex`).
3. **Model pick:** a single configurable default (codex), with alternatives shown. No
   task→agent mapping in v1.

## Components

### `hooks/lib/dispatch-classifier.js` (new)

Pure, dependency-free, no I/O — mirrors the style of `hooks/lib/classifier.js`.

```
classifyDispatch(prompt) -> {
  candidate: boolean,     // should we nudge?
  confidence: number,     // 0..0.95
  reasons: string[],      // e.g. ["verb:port", "files:3", "phrase:these files"]
  fileCount: number,      // path-like tokens detected
}
```

Policy:

```
candidate = hasFireVerb AND hasStructuralSignal AND NOT hasStrongSuppress

FIRE_VERBS      = port, convert, migrate, scaffold, generate, rewrite,
                  translate, bulk, boilerplate, transcribe, reformat
STRUCTURAL      = >=2 file-path-like tokens, OR one of the phrases:
                  "these files", "each of", "all the", "across the",
                  "every file", "the following files"
SUPPRESS        = why, debug, investigate, design, explain, "figure out",
                  "help me", "should i", "what is", "how do"
```

- **File-path-like token:** a whitespace token matching `/[\w./-]+\.[a-z0-9]{1,5}$/i` (has an
  extension) OR containing a `/` path separator. Used both as a structural signal and to
  report `fileCount`.
- **Word-boundary matching** for verbs/suppress terms (`\bKW\b`, case-insensitive) — reuse the
  same escaping approach as `classifier.js` so "reformatting" matches "reformat" but "import"
  does not match a stray "port".
- **Confidence:** `min(0.95, 0.5 + (fireHits + structuralHits) / (fireHits + structuralHits + suppressHits + 1) * 0.5)` —
  same 0.5-floor shape as the tier classifier. Exact denominator finalized in implementation;
  the property that matters: more fire/structural signal → higher, any suppress signal → lower.
- A strong suppress signal forces `candidate = false` regardless of confidence.
- Empty / nullish / signal-free prompt → `{ candidate: false, confidence: 0, reasons: [], fileCount: 0 }`.

The classifier does **not** know about the default model — it only decides "is this
dispatch-worthy." The hook owns the model string and message text (keeps the classifier pure
and independently testable).

### `hooks/dispatch-suggester.js` (new)

`UserPromptSubmit` hook. Contract identical to the other hooks (reads JSON stdin, writes JSON
stdout, always exits 0, logs every outcome to `~/.claude/hooks/orchestrator.log`).

```
1. read stdin, parse { prompt }
2. classifyDispatch(prompt)
3. if !candidate         -> logEvent(...,'skip'); emitEmpty()
4. if candidate:
     default = readDispatchDefault()          // registry key, fallback 'codex'
     others  = other registered model ids
     msg = "[orchestrator] -> dispatch candidate ("
           + fileCount + " files · matched {" + topReasons + "})\n"
           + "  suggested: /dispatch " + default
           + "   (or: " + others.join(' · ') + ")"
     logEvent(..., 'suggest', { default, conf })
     emit(userPromptContext(msg))
```

`readDispatchDefault()`:
- Read `${CLAUDE_CONFIG_DIR:-~/.claude}/orchestrator-models.json`.
- Return top-level `dispatch_default` if present and it names a registered model.
- Else the first `models[].id`. Else the literal `'codex'`.
- Any read/parse error → `'codex'` (never throws — the nudge is best-effort).

Uses existing `hook-utils.js` helpers: `readStdin`, `logEvent`, `emit`, `emitEmpty`,
`failSafe`, `userPromptContext`, `HOOKS_DIR`/`CLAUDE_DIR`.

### `orchestrator-models.json` (+1 key)

New top-level sibling to `models`:

```json
{ "version": 1, "dispatch_default": "codex", "models": [ ... ] }
```

`scripts/lib/validate-registry.py` must continue to pass. If it rejects unknown top-level
keys, relax it to ignore them (or explicitly allow `dispatch_default`). Verified during
implementation before relying on it.

### Registration

Add `dispatch-suggester.js` to the `UserPromptSubmit` array in:
- `~/.claude/settings.json` (live) — via `install.sh` merge
- `examples/settings.json` (the template the doctor/install merge from)
- `install.sh` (the registration-merge logic)

It coexists with `auto-budget-check.js`: both are `UserPromptSubmit` hooks, both may emit
`additionalContext`, and Claude Code merges the outputs. Neither depends on the other or on
ordering.

### `scripts/check-install.sh` (doctor)

Add a check under "Hook registration": `dispatch-suggester.js registered under
UserPromptSubmit`. Emits ✓/✗ like the others and contributes to the summary count.

## Data flow

```
user submits prompt
  └─ UserPromptSubmit fires both hooks (order-independent):
       auto-budget-check.js  -> budget advisory (unchanged)
       dispatch-suggester.js -> classifyDispatch
             ├─ candidate  -> inject nudge naming default + alternatives + reason
             └─ !candidate -> {} (silent)
  └─ Claude sees the nudge as additionalContext and offers to run /dispatch
  └─ user confirms -> existing /dispatch workflow (spec -> CLI -> smoke-test)
```

## Error handling

Every failure path degrades to the inert empty object and exit 0, consistent with the
project's fail-safe-but-loud convention:
- malformed stdin -> `failSafe` -> `{}`
- classifier throw -> `failSafe` -> `{}`
- registry unreadable -> default `'codex'`, still nudges
- no signal -> `{}` (silent, logged as `skip`)

The hook never blocks a turn and never rewrites the prompt.

## Testing

**`test/dispatch-classifier.test.js`** — golden table:
- Candidates: "port these 3 utils to typescript" (verb+phrase), "convert src/a.js src/b.js
  src/c.js to esm" (verb + ≥2 paths), "scaffold a component for each of the routes".
- Non-candidates (suppress traps): "why is the build slow" (suppress), "debug the deadlock"
  (suppress), "design a caching layer" (suppress), "add a field to the form" (no fire verb),
  "convert this" (verb but no structural signal).
- Substring traps: "import the module" must NOT fire on "port" (word boundary). "redesign the
  layout" must NOT be suppressed by "design" — `\bdesign\b` has no boundary inside "redesign",
  so it does not match; this is the intended behavior and is asserted in the golden table.
- Empty / null / signal-free -> `candidate:false, confidence:0`.

**`test/hook-contract.test.js`** — add three:
- candidate prompt -> `systemMessage` string + `hookSpecificOutput.hookEventName ===
  'UserPromptSubmit'` + `additionalContext` naming `/dispatch`.
- non-candidate prompt -> `{}`.
- malformed stdin -> `{}`.

**`test/shell-tests.sh`** — the doctor's fresh-install run must still exit 0 with the new
registration check passing (update expected registration set).

Run: `npm test` (`node --test && bash test/shell-tests.sh`).

## Out of scope (YAGNI, v1)

- Task→agent mapping (single configurable default only).
- Auto-running any CLI.
- Marker / `@codex` prefix syntax.
- Confidence threshold surfaced as config (hardcoded floor; revisit if noisy).

## Rollout

1. Land classifier + hook + tests (green `npm test`).
2. `./install.sh` to register + add the doctor check; restart Claude Code so the new hook loads.
3. Verify live: `/check-orchestrator` shows the new ✓; submit a porting-style prompt and
   confirm the nudge appears; submit a "why is X slow" prompt and confirm silence.
