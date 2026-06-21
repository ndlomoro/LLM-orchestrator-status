#!/usr/bin/env bash
# Refresh the cached Gemini active model identifier.
#
# Gemini CLI does not print its active model to stdout on normal runs, so
# the only reliable way to know which model is in use is to ask it directly.
# That round-trip takes ~9 seconds — far too slow to run on every statusline
# render. Instead we cache the result and refresh on a long interval (daily)
# or on demand.
#
# Writes: ~/.claude/gemini-model-cache.txt  (single line, full model ID)
#
# Exit codes:
#   0 = cache refreshed
#   1 = gemini CLI unavailable, or (with --verify) the model was rejected
#
# Usage: gemini-refresh-model-cache.sh [--quiet] [--verify]
#
#   --verify  Send a 1-token probe to confirm the account can access the model
#             before caching. OFF by default: the probe costs real Gemini quota
#             and ~9s of latency, so it must never fire automatically (e.g. from
#             the weekly-maintenance hook). The cached value is configuration
#             truth (GEMINI_DISPATCH_MODEL), not a self-report — so a probe is
#             not required for correctness.

set -uo pipefail

QUIET=0
VERIFY=0
for arg in "$@"; do
  case "$arg" in
    --quiet)  QUIET=1 ;;
    --verify) VERIFY=1 ;;
  esac
done

CACHE_FILE="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/gemini-model-cache.txt"

if ! command -v gemini >/dev/null 2>&1; then
  [ "$QUIET" -eq 0 ] && echo "error: gemini CLI not found" >&2
  exit 1
fi

# The cache reflects the model we're configured to DISPATCH with, not what
# Gemini self-reports. (Self-reporting is unreliable — when you force
# gemini-2.5-pro with -m, the model will still sometimes claim to be
# gemini-1.5-pro-001 because of its training.) What matters for the statusline
# is what we're actually requesting via dispatch.
GEMINI_DISPATCH_MODEL="${GEMINI_DISPATCH_MODEL:-gemini-3.1-pro-preview}"

# Optional access check — only when explicitly requested. A quick 1-token
# probe; an HTTP 4xx means the account doesn't have access to this model.
if [ "$VERIFY" -eq 1 ]; then
  PROBE_ERR="$(gemini --yolo -m "$GEMINI_DISPATCH_MODEL" -p "ok" 2>&1 | grep -E 'code: 4[0-9]{2}' | head -1)"
  if [ -n "$PROBE_ERR" ]; then
    [ "$QUIET" -eq 0 ] && echo "error: model $GEMINI_DISPATCH_MODEL rejected ($PROBE_ERR)" >&2
    exit 1
  fi
fi

printf "%s\n" "$GEMINI_DISPATCH_MODEL" > "$CACHE_FILE"
[ "$QUIET" -eq 0 ] && echo "cached: $GEMINI_DISPATCH_MODEL -> $CACHE_FILE"
exit 0
