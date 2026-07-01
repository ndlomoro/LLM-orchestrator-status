#!/usr/bin/env bash
# Install doctor for the LLM Orchestrator.
#
# Validates that the live ~/.claude install is actually wired up:
#   1. Symlinks resolve, and all point at the SAME repo as this doctor
#      (catches the "two clones / stale fork" class of defect).
#   2. Every installed hook file is registered in ~/.claude/settings.json
#      (an installed-but-unregistered hook never fires — the silent failure).
#   3. The model registry exists and is schema-valid.
#   4. The session-state file exists and is fresh (statusline is running).
#
# Exit code: 0 if no hard failures, 1 otherwise. Warnings never fail the run.
#
# Usage: check-install.sh [--quiet]

set -uo pipefail

QUIET=0
[ "${1:-}" = "--quiet" ] && QUIET=1

CLAUDE_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
SETTINGS="$CLAUDE_DIR/settings.json"

# Locate our own canonical repo: this script lives at <repo>/scripts/check-install.sh.
SELF="$(realpath "${BASH_SOURCE[0]}" 2>/dev/null || echo "${BASH_SOURCE[0]}")"
DOCTOR_REPO="$(cd "$(dirname "$SELF")/.." && pwd)"

# NOTE: helpers always `return 0` so `[ test ] && ok || fail` chains don't
# cascade into fail() just because printing was suppressed in --quiet mode.
PASS=0; WARN=0; FAIL=0
ok()   { PASS=$((PASS+1)); [ "$QUIET" -eq 0 ] && printf '  \033[32m✓\033[0m %s\n' "$1"; return 0; }
warn() { WARN=$((WARN+1)); [ "$QUIET" -eq 0 ] && printf '  \033[33m⚠\033[0m %s\n' "$1"; return 0; }
fail() { FAIL=$((FAIL+1)); printf '  \033[31m✗\033[0m %s\n' "$1"; return 0; }

section() { [ "$QUIET" -eq 0 ] && printf '\n\033[1m%s\033[0m\n' "$1"; return 0; }

# Resolve the repo root that a given symlink/file points into, or empty.
repo_of() {
  local p="$1" rp
  rp="$(realpath "$p" 2>/dev/null)" || return 1
  # Walk up to a directory containing statusline.sh + install.sh (the repo root).
  local d; d="$(dirname "$rp")"
  while [ "$d" != "/" ]; do
    if [ -f "$d/statusline.sh" ] && [ -f "$d/install.sh" ]; then echo "$d"; return 0; fi
    d="$(dirname "$d")"
  done
  return 1
}

[ "$QUIET" -eq 0 ] && printf '\033[1mLLM Orchestrator — install doctor\033[0m\n'
[ "$QUIET" -eq 0 ] && echo "canonical repo (this doctor): $DOCTOR_REPO"

# ── 1. Symlink integrity + single-source-of-truth ────────────────────────────
section "Symlinks & source repo"
SYMLINK_TARGETS=(
  "$CLAUDE_DIR/statusline.sh"
)
# Add any installed hooks/scripts to the resolve check.
for f in "$CLAUDE_DIR/hooks/"*.js "$CLAUDE_DIR/scripts/"*.sh; do
  [ -e "$f" ] && SYMLINK_TARGETS+=("$f")
done

MISMATCH_REPO=""
for tgt in "${SYMLINK_TARGETS[@]}"; do
  base="${tgt#$CLAUDE_DIR/}"
  if [ ! -e "$tgt" ]; then
    fail "$base — dangling or missing (symlink target does not resolve)"
    continue
  fi
  if [ -L "$tgt" ]; then
    r="$(repo_of "$tgt" || true)"
    if [ -z "$r" ]; then
      warn "$base — resolves, but not inside a recognizable repo"
    elif [ "$r" != "$DOCTOR_REPO" ]; then
      fail "$base — points at a DIFFERENT repo: $r"
      MISMATCH_REPO="$r"
    fi
  fi
done
if [ "$FAIL" -eq 0 ]; then ok "all symlinks resolve into $DOCTOR_REPO"; fi
if [ -n "$MISMATCH_REPO" ]; then
  warn "live install tracks a different clone than this repo — re-run ./install.sh from $DOCTOR_REPO to repoint"
fi

# ── 2. Hook registration in settings.json ─────────────────────────────────────
section "Hook registration (settings.json)"
if [ ! -f "$SETTINGS" ]; then
  fail "settings.json not found at $SETTINGS — no hooks can fire"
elif ! jq empty "$SETTINGS" 2>/dev/null; then
  fail "settings.json is not valid JSON"
else
  # statusLine
  if jq -e '.statusLine.command // "" | test("statusline\\.sh")' "$SETTINGS" >/dev/null; then
    ok "statusLine wired"
  else
    fail "statusLine not configured (the statusline feeds .session-state.json)"
  fi

  # For each installed hook file, confirm it's registered.
  check_hook() {
    local file="$1" event="$2" matcher="$3"
    [ -e "$CLAUDE_DIR/hooks/$file" ] || return 0  # not installed → nothing to check
    local q
    if [ -n "$matcher" ]; then
      q=".hooks[\"$event\"] // [] | any(.matcher==\"$matcher\" and ((.hooks//[]) | any(.command|test(\"$file\"))))"
    else
      q=".hooks[\"$event\"] // [] | any((.hooks//[]) | any(.command|test(\"$file\")))"
    fi
    if jq -e "$q" "$SETTINGS" >/dev/null 2>&1; then
      ok "$file registered under $event${matcher:+ (matcher=$matcher)}"
    else
      fail "$file is installed but NOT registered under $event${matcher:+ (matcher=$matcher)} — it will never fire"
    fi
  }
  check_hook "auto-budget-check.js"     "UserPromptSubmit" ""
  check_hook "dispatch-suggester.js"    "UserPromptSubmit" ""
  check_hook "ruflo-model-enforcer.js"  "PreToolUse"       "Agent"
  check_hook "weekly-maintenance.js"    "SessionStart"     ""
fi

# ── 3. Hook libraries present ─────────────────────────────────────────────────
section "Hook libraries"
ANY_HOOK=0
for f in "$CLAUDE_DIR/hooks/"*.js; do [ -e "$f" ] && ANY_HOOK=1; done
if [ "$ANY_HOOK" -eq 1 ]; then
  [ -e "$CLAUDE_DIR/hooks/lib/hook-utils.js" ] && ok "hooks/lib/hook-utils.js present" \
    || fail "hooks/lib/hook-utils.js missing — hooks will crash on require()"
  if [ -e "$CLAUDE_DIR/hooks/ruflo-model-enforcer.js" ]; then
    [ -e "$CLAUDE_DIR/hooks/lib/classifier.js" ] && ok "hooks/lib/classifier.js present" \
      || fail "hooks/lib/classifier.js missing — ruflo will crash on require()"
  fi
  if [ -e "$CLAUDE_DIR/hooks/dispatch-suggester.js" ]; then
    [ -e "$CLAUDE_DIR/hooks/lib/dispatch-classifier.js" ] && ok "hooks/lib/dispatch-classifier.js present" \
      || fail "hooks/lib/dispatch-classifier.js missing — dispatch-suggester will crash on require()"
  fi
else
  [ "$QUIET" -eq 0 ] && echo "  (no hooks installed)"
fi

# ── 4. Model registry ─────────────────────────────────────────────────────────
section "Model registry"
REGISTRY="$CLAUDE_DIR/orchestrator-models.json"
VALIDATOR="$CLAUDE_DIR/scripts/lib/validate-registry.py"
[ -f "$VALIDATOR" ] || VALIDATOR="$DOCTOR_REPO/scripts/lib/validate-registry.py"
if [ ! -f "$REGISTRY" ]; then
  fail "orchestrator-models.json not found — /dispatch and registry statusline rows won't work"
elif [ -f "$VALIDATOR" ]; then
  if out="$(python3 "$VALIDATOR" "$REGISTRY" 2>&1)"; then
    ok "registry valid ($out)"
  else
    fail "registry invalid: $out"
  fi
else
  jq empty "$REGISTRY" 2>/dev/null && ok "registry is valid JSON (schema validator unavailable)" \
    || fail "registry is not valid JSON"
fi

# ── 5. Session-state freshness ────────────────────────────────────────────────
section "Session state"
STATE="$CLAUDE_DIR/.session-state.json"
if [ ! -f "$STATE" ]; then
  warn ".session-state.json not found — statusline hasn't run yet (start Claude Code)"
else
  now="$(date +%s)"
  mt="$(stat -f %m "$STATE" 2>/dev/null || stat -c %Y "$STATE" 2>/dev/null || echo 0)"
  age=$((now - mt))
  if [ "$age" -lt 120 ]; then
    ok ".session-state.json fresh (${age}s old)"
  else
    warn ".session-state.json is ${age}s old — statusline may not be running"
  fi
fi

# ── Summary ───────────────────────────────────────────────────────────────────
[ "$QUIET" -eq 0 ] && printf '\n\033[1mSummary:\033[0m %d ok · %d warning(s) · %d failure(s)\n' "$PASS" "$WARN" "$FAIL"
if [ "$FAIL" -gt 0 ]; then
  [ "$QUIET" -eq 0 ] && echo "Fix the ✗ items above, then re-run. (Re-running ./install.sh repairs most of them.)"
  exit 1
fi
exit 0
