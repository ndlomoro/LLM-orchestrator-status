---
description: Diagnose the LLM Orchestrator install — verify hooks are wired, registry exists, and auto-routing can fire
---

Run the install doctor and report the result to the user.

## Steps

1. Run the doctor:

   ```bash
   ~/.claude/scripts/check-install.sh
   ```

2. Summarize the output for the user. Pay special attention to:
   - **Symlinks pointing at a different repo** — this is the "two clones" defect: the live `~/.claude` install tracks a stale clone instead of the canonical one. Fix: re-run `./install.sh` from the canonical repo to repoint the symlinks.
   - **Installed-but-unregistered hooks** — a hook file present in `~/.claude/hooks/` but missing from `~/.claude/settings.json` never fires. This is the usual reason "automatic" behavior (model routing, budget advisories) silently doesn't happen. Fix: re-run `./install.sh` (it merges the registrations) or merge the block from `examples/settings.json`.
   - **Missing model registry** — `/dispatch` and the per-model statusline rows won't work without `~/.claude/orchestrator-models.json`.

3. If the doctor exits non-zero, walk the user through the specific remediation for each ✗ item. Most are fixed by re-running `./install.sh` from the canonical repo. After any fix, remind them to restart Claude Code so new hook registrations load.

4. If everything passes, confirm the orchestrator is fully wired and note that routing decisions can be inspected with `/why-routed`.
