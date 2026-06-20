# Design: Dispatch to any CLI agent (Hermes + a generalized add-agent helper)

Date: 2026-06-20
Status: approved (pending written-spec review)
Branch: `feat/dispatch-any-cli-agent` (depends on `fix/auto-routing-install-integrity`)

## Problem

The orchestrator should be able to dispatch work to Hermes (a local agent CLI
currently running qwen 3.6) and, more generally, to **any other CLI-based
agent** the user has installed — without hand-editing `orchestrator-models.json`
each time.

## Key finding

Hermes exposes a one-shot CLI: `hermes -z "<PROMPT>" [-m MODEL] [--provider P] [--yolo]`.
This is the same invocation shape the orchestrator's model registry already
supports (`{prompt_text}` placeholder, exactly like `codex exec` and
`gemini -p`). The Hermes gateway HTTP API (port 8642) is opt-in and not running.
Therefore **no new dispatch transport is needed** — the work is (a) making
registration easy and (b) supporting an optional, env-gated extra flag so
auto-approve stays opt-in.

## Decisions (from brainstorming)

1. **Scope:** a generalized "register any CLI agent" helper, with Hermes as the
   first worked example. Not a Hermes-specific built-in.
2. **Autonomy:** Hermes dispatches use the configured default model (qwen 3.6)
   and do **not** auto-approve tools by default. Auto-approve (`--yolo`) is
   opt-in via an environment variable, mirroring `CODEX_BYPASS_SANDBOX`.

## Architecture

### Components

| Component | Responsibility | New/changed |
|---|---|---|
| `scripts/lib/registry-lib.sh` | Sourced helper exposing `emit_model_json()` and `merge_model_into_registry()` (dedupe by id, backup, validate via `validate-registry.py`). Extracted from the install wizard so registration logic is shared, not duplicated. | new (refactor) |
| `scripts/add-model.sh` | Standalone interactive "register one agent" flow. Prompts for id, binary path (autodetect), display name, model label, `args_template` (with placeholder help), 5h rate limit, color, and optional auto-approve env var. Merges into the existing registry **without** touching symlinks or settings. | new |
| `install.sh` | `--add-model` flag → calls `add-model.sh`. Existing model wizard refactored to source `registry-lib.sh` (no behavior change). | changed |
| `commands/add-agent.md` (`/add-agent`) | In-session wrapper: runs `~/.claude/scripts/add-model.sh`, or constructs + validates an entry, then confirms. | new |
| `scripts/llm-dispatch.sh` | Optional `extra_args_env` registry field: if present and that env var is non-empty, tokenize its value through `resolve-args.py` (same injection rejection) and append to argv. | changed |
| `scripts/lib/validate-registry.py` | Accept `extra_args_env` as an optional string field (absence is fine; presence must be a string). | changed |
| Hermes registry entry | Worked example written by the helper. | data |

### `extra_args_env` mechanism

A single new **optional** registry field, general to any agent:

```json
{
  "id": "hermes",
  "command": "hermes",
  "args_template": "-z {prompt_text}",
  "extra_args_env": "HERMES_EXTRA_ARGS",
  "model_label": "qwen-3.6",
  "color": "#7c3aed",
  "last_file": "~/.claude/hermes-last.json"
}
```

- Env unset (default) → safe, no extra flags.
- `export HERMES_EXTRA_ARGS=--yolo` → unattended/auto-approve runs.
- The value is parsed by `resolve-args.py`, so it cannot smuggle in
  `; rm -rf`, `$(...)`, pipes, or redirection.

### Data flow

Registering (one-time):
```
/add-agent  OR  install.sh --add-model
  → add-model.sh prompts
  → emit_model_json() → merge_model_into_registry()
  → validate-registry.py gate (refuse write on failure; back up first)
  → orchestrator-models.json updated (dedupe by id, last wins)
```

Dispatching:
```
/dispatch hermes <task>
  → llm-dispatch.sh hermes <spec> [task-name]
  → resolve base argv from args_template ("-z {prompt_text}")
  → if entry.extra_args_env set AND $<that var> non-empty:
        tokenize value via resolve-args.py; append to argv
  → exec: hermes -z "<spec contents>" [--yolo when HERMES_EXTRA_ARGS=--yolo]
  → write hermes-last.json
  → statusline renders the row via the existing registry path (no code change)
```

## Error handling

- `add-model.sh` backs up the existing registry, then refuses to write if the
  result fails `validate-registry.py` (required fields, unique id).
- Duplicate id → last-wins dedupe (existing `unique_by(.id)`), with a notice.
- `extra_args_env` value with shell metacharacters → dispatch fails loud
  (`resolve-args.py` rejects); the command never executes.
- `extra_args_env` named but the env var is unset → silently ignored (the
  common default — safe mode).
- Missing `command` on `$PATH` at dispatch time → existing llm-dispatch error.

## Testing

Extends the existing harness (no new framework).

- `test/shell-tests.sh`:
  - `add-model.sh` appends a valid entry, dedupes a repeat id, and refuses an
    invalid entry (missing required field).
  - Dispatcher **honors** `extra_args_env` when the env var is set (stub CLI
    receives the extra flag in its args), **ignores** it when unset, and
    **rejects injection** supplied via the env value (no sentinel file created).
- `scripts/lib/validate-registry.py`: an entry with `extra_args_env` (string)
  validates; the field's absence does not break existing entries.
- The generated Hermes entry validates against the schema.

## Out of scope

- Hermes-specific token/cost scraping for the statusline (`tokens` stays `null`,
  like the generic dispatcher today). Can be added later if wanted.
- The Hermes gateway HTTP transport (port 8642) — CLI dispatch covers the need.
- A GUI/TUI for registration; the helper stays CLI/slash-command based.
- Dedicated `/dispatch-hermes` shortcut or a built-in statusline row tuned for
  Hermes — the generic `/dispatch hermes` + registry row already cover it.

## Notes

- `add-model.sh` and `install.sh` locate `registry-lib.sh` / `validate-registry.py`
  via `realpath` on `$BASH_SOURCE`, so they work whether run from the repo or
  through the `~/.claude` symlinks.
- Hermes binary resolved at registration via `command -v hermes`
  (`~/.local/bin/hermes` on this machine).
