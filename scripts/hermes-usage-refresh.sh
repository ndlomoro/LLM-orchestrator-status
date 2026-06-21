#!/usr/bin/env bash
# Refresh the Hermes usage cache that the statusline reads.
#
# `hermes insights` is accurate but slow (~30s), so the statusline never calls
# it inline — it triggers THIS script in the background at most every ~30 min
# and reads the cached value instantly. Output written to the cache is a single
# line: "<total_tokens>|<window_label>"  e.g.  "56964390|24h"
#
# Env overrides:
#   HERMES_BIN          path to the hermes CLI (default: ~/.local/bin/hermes)
#   HERMES_USAGE_DAYS   window to analyze (default: 1 → labelled "24h")
set -euo pipefail

CACHE="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/hermes-usage-cache"
HERMES="${HERMES_BIN:-$HOME/.local/bin/hermes}"
DAYS="${HERMES_USAGE_DAYS:-1}"

command -v "$HERMES" >/dev/null 2>&1 || exit 0

out=$("$HERMES" insights --days "$DAYS" 2>/dev/null) || exit 0

# Parse e.g. "  Total tokens:      56,964,390"
toks=$(printf '%s\n' "$out" \
  | sed -nE 's/.*Total tokens:[[:space:]]*([0-9,]+).*/\1/p' \
  | head -1 | tr -d ',')
[ -z "$toks" ] && exit 0

if [ "$DAYS" = "1" ]; then wl="24h"; else wl="${DAYS}d"; fi

# Atomic write so a half-written cache is never read.
tmp="$CACHE.tmp.$$"
printf '%s|%s' "$toks" "$wl" > "$tmp" && mv -f "$tmp" "$CACHE"
