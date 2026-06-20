---
description: Explain the most recent RuFlo model-routing decision (why a task was sent to a given tier)
---

Read and explain the last automatic model-routing decision made by the RuFlo enforcer hook.

## Steps

1. Read the last-route record:

   ```bash
   cat ~/.claude/hooks/ruflo-last-route.txt
   ```

   It is a JSON object with: `action` (REWRITE / AGREE / PASSTHROUGH), `requested` (the model the Agent call asked for), `chosen` (the model RuFlo settled on), `tier`, `confidence`, `reason`, `reasons` (the matched keywords, as `tier:keyword`), and a truncated `description`.

2. If you need more history, scan the unified log for recent `ruflo | route` lines:

   ```bash
   grep ' | ruflo | route | ' ~/.claude/hooks/orchestrator.log | tail -20
   ```

3. Explain the decision to the user in plain language:
   - What was requested vs what was chosen, and whether it was a rewrite, an agreement, or a passthrough.
   - **Why**: cite the matched keywords from `reasons` and the confidence. If the `reason` is `downgrade-guard`, explain that RuFlo declined to downgrade from the requested model because the signal wasn't strong enough (it needs ≥70% confidence and ≥2 keyword hits to demote). If `low-confidence` or `no-signal`, explain that no clear routing signal was found so the requested model was kept.

4. If the file does not exist, tell the user RuFlo hasn't routed anything yet this install — confirm it's wired up by running `/check-orchestrator` (or `~/.claude/scripts/check-install.sh`).

To tune the routing keywords or thresholds, edit `hooks/lib/classifier.js` in the repo.
