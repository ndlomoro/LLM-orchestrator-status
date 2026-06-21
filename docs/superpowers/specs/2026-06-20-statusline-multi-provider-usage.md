# PRD — Statusline restyle, row alignment & real per-provider usage

_Date: 2026-06-20 · Branch: `feat/dispatch-any-cli-agent`_

## Problem Statement

The orchestrator statusline worked, but it didn't read like an instrument the user
trusted at a glance:

- It looked generic — saturated green/yellow/red gauges, bracketed `[████░░]` bars,
  bright-white values, and an ASCII `|` between every field. The user explicitly wanted
  a cleaner, more futuristic, "Palantir-like" surface.
- The per-model dispatch rows were **misaligned** — each row's first separator and gauge
  landed at a different column because labels had different widths.
- The dispatch rows showed a **made-up budget** (`0/50`, `0/100`) — a self-set cap that
  carried no real information about how much of each provider the user had actually used.
- Provider coverage was stale: **hermes** was installed but never registered (so it never
  appeared), **gemini** was deprecated in favor of Google **antigravity (agy)**, and
  **copilot** wasn't represented at all.
- Separately, dispatching a task to several of the CLIs **silently hung or failed** — the
  generic dispatcher left stdin open, so non-interactive agent CLIs blocked waiting for
  input, and `codex exec` refused to run outside a git repo.

## Solution

A restyle of the statusline into a calm, near-monochrome "instrument" surface; true
column alignment across all rows; replacement of the fake cap with **real usage data
sourced per provider**; an expanded, color-keyed provider set; and a fix to the dispatcher
so non-interactive dispatch works across every registered CLI.

From the user's perspective:

- The statusline is quiet steel-on-near-black, with a single icy-blue accent reserved for
  live values (the next reset clock, a recent dispatch). Warmth (amber/red) appears only
  when a gauge is genuinely high, so color now _means_ something.
- Gauges are thin instrument lines (`━` fills a `─` track), not chunky blocks.
- Every row lines up at the first separator and the gauge column.
- Each provider shows what is actually measurable about it: Codex shows a **true
  rate-limit percentage** with a reset countdown; Gemini/Antigravity/Copilot show **real
  volume consumed**; Hermes shows its **real token total** from a background-cached
  `hermes insights` pull.
- Providers are color-keyed for instant identification: Anthropic orange, codex grey,
  antigravity violet, hermes teal, copilot rose.
- Dispatch to any registered CLI runs non-interactively without hanging.

## User Stories

1. As an orchestrator user, I want the statusline to look like a calm instrument panel, so that it doesn't read as a generic developer widget.
2. As a user, I want a near-monochrome palette with one cool accent, so that color draws my eye only to what matters.
3. As a user, I want the gauge to escalate to amber/red only when a value is genuinely high, so that warmth on the row signals a real condition.
4. As a user, I want thin instrument-line gauges instead of chunky blocks, so that the bar reads as a needle, not pixels.
5. As a user, I want the empty part of a gauge to recede into the background, so that the filled level is what I notice.
6. As a user glancing at the panel, I want every row to line up at the first separator, so that the rows read as a coherent table.
7. As a user, I want the gauge column to align across rows, so that I can compare levels vertically.
8. As a user, I want the Anthropic model name in orange and bold, so that the active session model is the anchor of the panel.
9. As a user, I want each dispatch provider in a distinct color, so that I can identify a row without reading its name.
10. As a user, I want the absolute reset time (e.g. `→ 20:00`) on the 5h and weekly limits, so that I can plan around when my budget refreshes.
11. As a user, I want the relative time-until-reset shown alongside, so that I know how long I have at a glance.
12. As a user, I do not want a self-invented dispatch cap, so that I am not shown a number that means nothing.
13. As a Codex user, I want my real rate-limit percentage and reset window, so that I know how much of my actual Codex limit I have used.
14. As a Gemini/Antigravity/Copilot user, I want the real volume I have consumed in the last 5h, so that I have a true sense of recent usage even when no provider quota is published.
15. As a Hermes user, I want my real token total, so that I can see how much my local agent has consumed.
16. As a user, I do not want the statusline to become slow, so that a slow usage source (Hermes insights) must be cached in the background rather than queried on every render.
17. As a user with Hermes installed, I want it to appear in the statusline, so that all my agents are represented.
18. As a user migrating off Gemini, I want to remove it from the panel, so that deprecated providers do not clutter the view.
19. As a user adopting Antigravity, I want `agy` registered as a provider, so that it shows alongside the others.
20. As a user of GitHub Copilot CLI, I want it registered as a provider, so that its dispatches and usage are tracked.
21. As a user, I want to add a new provider by editing a single registry file, so that I do not have to touch the statusline script.
22. As a user, I want a provider's usage source declared as a field in the registry, so that a new model can opt into the right probe declaratively.
23. As a user dispatching a task to any CLI, I want it to run non-interactively without hanging, so that automated dispatch is reliable.
24. As a user dispatching to Codex, I want it to run outside a git repo, so that dispatch is not blocked by a trusted-directory check.
25. As a user, I want the dispatch result (status, elapsed, last task) reflected on the provider's row, so that I can confirm a dispatch happened and whether it succeeded.
26. As a user, I want a clear signal when a provider needs re-authentication or is out of quota, so that I know the failure is provider-side, not a bug.
27. As a maintainer, I want the legacy hardcoded Codex+Gemini fallback to keep working when no registry exists, so that older installs are unaffected.

## Implementation Decisions

**Statusline palette (deep module: color tokens).** A single `:root`-style block of
truecolor tokens drives the whole render. Semantic roles — `FORE`, `STEEL`, `MUTED`,
`ACCENT`, `GOOD`/`WARN`/`CRIT`, `GAUGE`, `TRACK`, `RULE` — are defined once; the legacy
names (`GRAY`/`WHITE`/`CYAN`/`GREEN`/…) are aliased onto the new values so the assembly
section adopts the palette without renames. Accent is reserved for live values only.

**Gauge rendering (deep module: `make_bar`).** Interface unchanged: `make_bar <pct> [width]`.
The fill is a heavy rule `━` over a light-rule `─` track, no bracket housing. Color is
monochrome `GAUGE` by default and escalates to `WARN` at ≥70% and `CRIT` at ≥90%. The
percent label always carries exact precision, so the needle can be quantized to whole cells.
Default width reduced to 8.

**Row alignment (deep module: visible-width padding).** A `visible_width` helper strips ANSI
SGR codes and counts display columns (UTF-8 aware). Each row is built as a `(lead, rest)`
pair; after all rows are collected, every lead is padded with spaces to the widest visible
lead, so the first separator — and the equal-width gauge after it — align vertically. Row 1
(the Anthropic/session row) participates in the same padding pass.

**Per-provider usage (deep module: usage probe).** A new optional `usage_probe` field on each
registry entry selects how the row's usage segment is sourced:

- `codex_sessions` — parse the newest Codex session rollout JSONL and read the last
  `rate_limits.primary` event. Render a real gauge from `used_percent`, a window label from
  `window_minutes`, and a reset countdown from `resets_at`. Decision verified against the
  live data shape:

  ```
  payload.rate_limits.primary = { used_percent, window_minutes, resets_at }
  ```

- `volume` — sum the bytes (≈chars) of this model's dispatch logs in the last 5h. No cap,
  no percentage — honest volume for providers that publish no quota.
- `hermes_insights` — read a cached token total; trigger a background refresh when the cache
  is older than 30 minutes (never inline, because `hermes insights` takes ~30s).
- unset — preserve the legacy dispatch-count-vs-cap behavior for back-compat.

**Hermes usage cache (deep module: refresh script).** A standalone `hermes-usage-refresh.sh`
runs `hermes insights`, parses the total-tokens line, and writes
`<total_tokens>|<window_label>` to `~/.claude/hermes-usage-cache` via an atomic rename. The
statusline reads the cache instantly and fires the refresh in the background at most every
30 minutes.

**Model registry.** `orchestrator-models.json` is the single place to add/remove/recolor a
provider. This change: removed gemini (deprecated); added antigravity (`agy`, violet,
`volume` probe) and copilot (rose, `volume` probe); set codex grey, hermes teal; added
`usage_probe` to each; set codex `args_template` to `exec --skip-git-repo-check {prompt_text}`.
The per-render dispatch-row cap was raised from 5 to 8 to fit the expanded set.

**Dispatcher (`llm-dispatch.sh`).** The dispatched CLI is now invoked with stdin redirected
from `/dev/null`, so non-interactive agent CLIs (codex exec, copilot, agy, hermes) do not
block waiting on stdin or interactive prompts. Verified: this unblocked codex, hermes, and
antigravity, which previously hung.

## Testing Decisions

A good test here exercises **external behavior** — the rendered string and the parsed
values — not internal variables. Bash unit coverage can drive each pure function via stdin
and assert on stdout.

- **`make_bar`** — assert the fill/track glyph counts and the escalation color thresholds
  for representative percentages (0, 5, 50, 70, 90, 100) and widths. Pure function, ideal
  for a table-driven test.
- **`visible_width` + alignment** — feed a set of leads with ANSI codes and multibyte glyphs
  (`╰`, `━`) and assert the first separator lands at the same column across rows.
- **`codex_sessions` probe parsing** — given a captured rollout JSONL fixture, assert the
  extracted `used_percent` / `window_minutes` / `resets_at` and the window label mapping
  (300→"5h", 10080→"7d", 43200→"30d").
- **`hermes-usage-refresh.sh` parsing** — given a captured `hermes insights` output fixture,
  assert the cache line is `<digits>|<window>` with commas stripped.
- **`llm-dispatch.sh`** — with a stub CLI on PATH, assert a prompt dispatches non-interactively
  (does not hang on a CLI that reads stdin), writes the last-run JSON, and passes the exit
  code through. Prior art: the existing `resolve-args.py` / `validate-registry.py` helpers
  already have a testable, side-effect-free shape to imitate.

Recommended priority: `make_bar` and the alignment padding (highest blast radius), then the
`codex_sessions` parser (most complex parsing), then the dispatcher stdin behavior
(regression guard for the bug fixed here).

## Out of Scope

- A `copilot_sessions` probe that reads Copilot's real per-session token counts
  (`usage.inputTokens/outputTokens`). Copilot is registered as a `volume` provider for now;
  the richer token probe is a follow-up.
- Gemini re-authentication. Gemini was removed; if reintroduced, its expired OAuth token
  needs an interactive browser login that the harness cannot complete.
- Resolving Copilot's exhausted monthly quota (provider-side / account concern).
- Committing the model registry itself — it is user-local config under `~/.claude`, not the
  repo. A shipped default template is noted as a possible follow-up.
- Showing a second Codex rate-limit window (the API exposes a `secondary` window that was
  null at capture time); only `primary` is rendered.

## Further Notes

- Dispatch test results on this machine: **codex ✅, hermes ✅, antigravity ✅** reply
  correctly; **copilot** dispatches but the account is over its monthly quota; **gemini**
  needed re-auth and was removed as deprecated.
- The statusline change is live via the `~/.claude` symlinks and refreshes on the next tick;
  no restart required.
- Heterogeneous rows are an accepted, honest tradeoff: only Codex publishes a true
  percentage, so volume is the substitute elsewhere. The first separator still aligns.
