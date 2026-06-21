#!/usr/bin/env bash
# Claude Code status line — shows Claude context/rate-limits, Codex, and
# Gemini dispatch activity on up to three rows. When ~/.claude/orchestrator-models.json
# is present (Layer 2), additional model rows are rendered dynamically from that
# registry (up to 5 total, skipping uninstalled CLIs). Falls back to the
# original hardcoded Codex + Gemini rows when the registry does not exist.
# Writes a session-state cache to ~/.claude/.session-state.json that the
# /budget-check and /execute-at-reset slash commands and the auto-budget-check
# hook read.

input=$(cat)

# Base config dir — honors CLAUDE_CONFIG_DIR so a second account (e.g. claude-blu,
# which runs with CLAUDE_CONFIG_DIR=~/.claude-blu) gets a fully isolated orchestrator.
# Defaults to ~/.claude. External CLI homes (~/.codex, ~/.gemini, ~/.hermes) are NOT
# config-dir-relative and stay as-is.
CLAUDE_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"

# ── Write session state cache so slash commands can read current rate-limit
# state without re-plumbing Claude Code's internal session info. Statusline
# already gets this every ~10s via stdin, so it's the cheapest capture point.
SESSION_STATE="$CLAUDE_DIR/.session-state.json"
echo "$input" | jq --arg ts "$(date -u +%s)" '{
  timestamp: ($ts | tonumber),
  model: (.model.display_name // null),
  context_window: (.context_window // {}),
  rate_limits: (.rate_limits // {}),
  cost: (.cost // {}),
  cwd: (.workspace.current_dir // .cwd // null)
}' > "$SESSION_STATE" 2>/dev/null || true

# ── Colors (truecolor — bypasses terminal theme remapping) ────────────────────
# Palette v2 — "instrument accent": steel base, a single icy-blue accent for
# live values, and a desaturated status trio (Palantir-leaning). Legacy variable
# names are retained but recolored in place, so the assembly section below needs
# no renames; semantic aliases (FORE/STEEL/MUTED/ACCENT/GOOD/WARN/CRIT) are added
# for the rows that adopt the new hierarchy explicitly.
RESET='\033[0m'
DIM='\033[2m'
BOLD='\033[1m'

# Semantic roles
FORE='\033[38;2;185;195;205m'    # primary readable text
STEEL='\033[38;2;130;145;160m'   # numeric values / secondary data
MUTED='\033[38;2;90;100;110m'    # labels, separators, structural chrome
ACCENT='\033[38;2;80;175;220m'   # icy blue — live/hot values ONLY
GOOD='\033[38;2;70;185;130m'
WARN='\033[38;2;195;170;80m'
CRIT='\033[38;2;210;80;80m'
GAUGE='\033[38;2;120;140;158m'   # monochrome gauge fill (steel-blue) — calm default
TRACK='\033[38;2;55;62;70m'      # gauge empty track — recedes into the ground

# Legacy names recolored to the v2 palette so existing references adopt it.
GRAY="$MUTED"
WHITE="$STEEL"
CYAN="$ACCENT"
GREEN="$GOOD"
YELLOW="$WARN"
RED="$CRIT"
SILVER="$FORE"
ORANGE='\033[38;2;200;130;60m'        # desaturated amber — model identity
CODEX_GREEN='\033[38;2;16;163;127m'   # brand
GEMINI_PURPLE='\033[38;2;140;80;225m' # desaturated brand

RULE='\033[38;2;64;72;82m'       # hairline separator — recedes into the ground
SEP="${RULE}  │  ${RESET}"

# ── Helpers ───────────────────────────────────────────────────────────────────
pct_color() {
  local p=$1
  [ "$p" -lt 0 ] && p=0
  [ "$p" -gt 100 ] && p=100
  # Smooth RGB gradient: good (70,185,130) → warn (195,170,80) → crit (210,80,80)
  local r g b
  if [ "$p" -le 50 ]; then
    r=$(awk "BEGIN{printf \"%d\", 70  + ($p/50)*(195-70)  + 0.5}")
    g=$(awk "BEGIN{printf \"%d\", 185 + ($p/50)*(170-185) + 0.5}")
    b=$(awk "BEGIN{printf \"%d\", 130 + ($p/50)*(80-130)  + 0.5}")
  else
    local x=$((p - 50))
    r=$(awk "BEGIN{printf \"%d\", 195 + ($x/50)*(210-195) + 0.5}")
    g=$(awk "BEGIN{printf \"%d\", 170 + ($x/50)*(80-170)  + 0.5}")
    b=$(awk "BEGIN{printf \"%d\", 80  + ($x/50)*(80-80)   + 0.5}")
  fi
  echo "\033[38;2;${r};${g};${b}m"
}

# make_bar <percent 0-100> [width=10] — gradient bar with 1/8th resolution
make_bar() {
  local pct=$1
  local width=${2:-8}
  local filled
  filled=$(awk "BEGIN{printf \"%d\", ($pct/100)*$width + 0.5}")
  [ "$filled" -lt 0 ] && filled=0
  [ "$filled" -gt "$width" ] && filled=$width
  [ "$pct" -gt 0 ] && [ "$filled" -eq 0 ] && filled=1
  local empty=$((width - filled))

  # Monochrome by default; escalate to warn/crit ONLY when genuinely high, so a
  # normal row stays calm. A thin instrument line — a heavy rule fills, a light
  # rule is the track — not a chunky block. The % label carries exact precision.
  local color="$GAUGE"
  [ "$pct" -ge 70 ] && color="$WARN"
  [ "$pct" -ge 90 ] && color="$CRIT"

  local fbar="" tbar="" i
  for ((i=0; i<filled; i++)); do fbar+="━"; done
  for ((i=0; i<empty; i++));  do tbar+="─"; done
  printf "${color}%s${TRACK}%s${RESET}" "$fbar" "$tbar"
}

# Format time until a reset target as e.g. "1h 49m". Accepts either a Unix
# epoch integer (what Claude Code sends via stdin) or an ISO-8601 string.
# Optional 2nd arg: window seconds. If the target is in the past, advance
# it by the window size until it's in the future. This handles CC's staleness
# where resets_at lags ~minutes behind when the rolling window actually rolls.
time_until() {
  local v=$1
  local window=${2:-0}
  [ -z "$v" ] || [ "$v" = "null" ] && return
  local target_sec
  if [[ "$v" =~ ^[0-9]+$ ]]; then
    target_sec=$v
  else
    local clean="$v"
    case "$clean" in
      *.*Z)  clean="${clean%.*}Z" ;;
      *.*)   clean="${clean%.*}Z" ;;
      *Z)    : ;;
      *)     clean="${clean}Z" ;;
    esac
    target_sec=$(date -j -u -f "%Y-%m-%dT%H:%M:%SZ" "$clean" +%s 2>/dev/null)
    [ -z "$target_sec" ] && return
  fi
  local now_sec diff_sec
  now_sec=$(date -u +%s)
  diff_sec=$((target_sec - now_sec))
  if [ "$diff_sec" -le 0 ] && [ "$window" -gt 0 ]; then
    while [ "$diff_sec" -le 0 ]; do
      target_sec=$((target_sec + window))
      diff_sec=$((target_sec - now_sec))
    done
  fi
  [ "$diff_sec" -le 0 ] && return
  local d=$((diff_sec / 86400))
  local h=$(((diff_sec % 86400) / 3600))
  local m=$(((diff_sec % 3600) / 60))
  local s=$((diff_sec % 60))
  if   [ "$d" -gt 0 ]; then printf "%dd %dh" "$d" "$h"
  elif [ "$h" -gt 0 ]; then printf "%dh %dm" "$h" "$m"
  elif [ "$m" -gt 0 ]; then printf "%dm" "$m"
  else printf "%ds" "$s"
  fi
}

# Format a reset target as local HH:MM. Accepts the same input shapes as
# time_until (Unix epoch or ISO-8601). Rolls the target forward by `window`
# when the source timestamp is stale (Claude Code's resets_at can lag the
# actual rolling window).
reset_clock() {
  local v=$1
  local window=${2:-0}
  [ -z "$v" ] || [ "$v" = "null" ] && return
  local target_sec
  if [[ "$v" =~ ^[0-9]+$ ]]; then
    target_sec=$v
  else
    local clean="$v"
    case "$clean" in
      *.*Z)  clean="${clean%.*}Z" ;;
      *.*)   clean="${clean%.*}Z" ;;
      *Z)    : ;;
      *)     clean="${clean}Z" ;;
    esac
    target_sec=$(date -j -u -f "%Y-%m-%dT%H:%M:%SZ" "$clean" +%s 2>/dev/null)
    [ -z "$target_sec" ] && return
  fi
  local now_sec
  now_sec=$(date -u +%s)
  if [ "$((target_sec - now_sec))" -le 0 ] && [ "$window" -gt 0 ]; then
    while [ "$((target_sec - now_sec))" -le 0 ]; do
      target_sec=$((target_sec + window))
    done
  fi
  date -j -f "%s" "$target_sec" "+%H:%M" 2>/dev/null
}

# ── Model ─────────────────────────────────────────────────────────────────────
model_name=$(echo "$input" | jq -r '.model.display_name // "Unknown"')
model_part="${ORANGE}${BOLD}${model_name}${RESET}"

# ── Context usage + bar (+ auto-compact warning at 80%) ───────────────────────
ctx_pct=$(echo "$input" | jq -r '.context_window.used_percentage // 0')
ctx_int=$(printf '%.0f' "$ctx_pct")
ctx_bar=$(make_bar "$ctx_int" 8)
ctx_color=$(pct_color "$ctx_int")
if [ "$ctx_int" -ge 80 ]; then
  ctx_part="${ctx_bar} ${WHITE}${ctx_int}%${RESET} ${RED}${BOLD}⚠${RESET}"
else
  ctx_part="${ctx_bar} ${WHITE}${ctx_int}%${RESET}"
fi

# ── 5-hour rate limit + bar + reset countdown ─────────────────────────────────
five_pct=$(echo "$input" | jq -r '.rate_limits.five_hour.used_percentage // empty')
if [ -n "$five_pct" ]; then
  five_int=$(printf '%.0f' "$five_pct")
  five_bar=$(make_bar "$five_int" 8)
  five_color=$(pct_color "$five_int")
  five_reset=$(echo "$input" | jq -r '.rate_limits.five_hour.resets_at // empty')
  five_eta=$(time_until "$five_reset" 18000)
  five_part="${DIM}5h${RESET} ${five_bar} ${WHITE}${five_int}%${RESET}"
  if [ -n "$five_eta" ]; then
    five_clock=$(reset_clock "$five_reset" 18000)
    if [ -n "$five_clock" ]; then
      five_part="${five_part} ${CYAN}${five_eta} → ${five_clock}${RESET}"
    else
      five_part="${five_part} ${CYAN}${five_eta}${RESET}"
    fi
  fi
else
  five_part=""
fi

# ── Weekly rate limit + bar + reset countdown ────────────────────────────────
seven_pct=$(echo "$input" | jq -r '
  .rate_limits.weekly.used_percentage //
  .rate_limits.seven_day.used_percentage //
  empty
')
if [ -n "$seven_pct" ]; then
  seven_int=$(printf '%.0f' "$seven_pct")
  seven_bar=$(make_bar "$seven_int" 8)
  seven_color=$(pct_color "$seven_int")
  seven_reset=$(echo "$input" | jq -r '
    .rate_limits.weekly.resets_at //
    .rate_limits.seven_day.resets_at //
    empty
  ')
  seven_eta=$(time_until "$seven_reset" 604800)
  seven_part="${DIM}7d${RESET} ${seven_bar} ${WHITE}${seven_int}%${RESET}"
  if [ -n "$seven_eta" ]; then
    seven_clock=$(reset_clock "$seven_reset" 604800)
    if [ -n "$seven_clock" ]; then
      seven_part="${seven_part} ${DIM}${seven_eta} → ${seven_clock}${RESET}"
    else
      seven_part="${seven_part} ${DIM}${seven_eta}${RESET}"
    fi
  fi
else
  seven_part=""
fi

# ── Cache hit % + savings $ ──────────────────────────────────────────────────
cache_read=$(echo "$input" | jq -r '
  .context_window.cache_read_tokens //
  .context_window.cache_read_input_tokens //
  .usage.cache_read_input_tokens //
  0
')
input_total=$(echo "$input" | jq -r '.context_window.total_input_tokens // 0')
cache_part=""
if [ "$input_total" -gt 0 ] && [ "$cache_read" -gt 0 ]; then
  cache_pct=$(awk "BEGIN{printf \"%d\", ($cache_read/$input_total)*100 + 0.5}")
  [ "$cache_pct" -gt 100 ] && cache_pct=100
  if   [ "$cache_pct" -ge 70 ]; then cache_color="${GREEN}"
  elif [ "$cache_pct" -ge 40 ]; then cache_color="${YELLOW}"
  else cache_color="${DIM}${WHITE}"
  fi
  # Savings: cache reads are ~90% cheaper than full input. Price by model tier.
  # Defaults are per-1M-input-token list prices; override per tier via env vars
  # (ORCH_PRICE_OPUS / ORCH_PRICE_SONNET / ORCH_PRICE_HAIKU) so the figure stays
  # accurate as Anthropic adjusts pricing without editing this script.
  case "$model_name" in
    *[Oo]pus*)   in_price="${ORCH_PRICE_OPUS:-15.00}" ;;
    *[Ss]onnet*) in_price="${ORCH_PRICE_SONNET:-3.00}" ;;
    *[Hh]aiku*)  in_price="${ORCH_PRICE_HAIKU:-0.80}" ;;
    *)           in_price="${ORCH_PRICE_SONNET:-3.00}" ;;
  esac
  saved=$(awk "BEGIN{printf \"%.2f\", ($cache_read/1000000)*$in_price*0.9}")
  cache_part="${DIM}cache${RESET} ${cache_color}${cache_pct}%${RESET}"
fi

# ── Cost ──────────────────────────────────────────────────────────────────────
cost_usd=$(echo "$input" | jq -r '.cost.total_cost_usd // 0')
cost=$(awk "BEGIN{printf \"%.2f\", $cost_usd}")
cost_part="${WHITE}\$${cost}${RESET}"

# ── Session elapsed minutes ───────────────────────────────────────────────────
elapsed_ms=$(echo "$input" | jq -r '
  .cost.total_duration_ms //
  .session.duration_ms //
  .session_duration_ms //
  0
')
elapsed_min=$(awk "BEGIN{printf \"%d\", $elapsed_ms/60000}")
elapsed_part="${WHITE}${elapsed_min}m${RESET}"

# ── Git branch (with dirty flag) or project basename fallback ─────────────────
cwd=$(echo "$input" | jq -r '.workspace.current_dir // .cwd // ""')
branch=""
dirty=""
loc_part=""
if [ -n "$cwd" ]; then
  branch=$(git -C "$cwd" --no-optional-locks symbolic-ref --short HEAD 2>/dev/null)
  if [ -n "$branch" ]; then
    # Parse GitHub owner from origin remote (disambiguates multiple git accounts)
    remote_url=$(git -C "$cwd" --no-optional-locks config --get remote.origin.url 2>/dev/null)
    owner=""
    if [ -n "$remote_url" ]; then
      url="${remote_url%.git}"
      parent="${url%/*}"
      owner="${parent##*/}"
      owner="${owner##*:}"
    fi

    # Only display @owner if it matches one of the user's locally-authenticated
    # gh accounts. Without this check, anyone who clones someone else's repo
    # would see that owner's handle in their statusline.
    is_my_account=0
    if [ -n "$owner" ] && command -v gh >/dev/null 2>&1; then
      gh_accounts_cache="$CLAUDE_DIR/.gh-accounts-cache"
      cache_age=99999
      if [ -f "$gh_accounts_cache" ]; then
        cache_mtime=$(stat -f %m "$gh_accounts_cache" 2>/dev/null || stat -c %Y "$gh_accounts_cache" 2>/dev/null || echo 0)
        cache_age=$(( $(date +%s) - cache_mtime ))
      fi
      if [ ! -f "$gh_accounts_cache" ] || [ "$cache_age" -gt 3600 ]; then
        gh auth status 2>&1 | sed -nE 's/.*Logged in to github\.com account ([^ ]+).*/\1/p' > "$gh_accounts_cache" 2>/dev/null || true
      fi
      if [ -f "$gh_accounts_cache" ] && grep -Fxq "$owner" "$gh_accounts_cache" 2>/dev/null; then
        is_my_account=1
      fi
    fi

    if [ -n "$owner" ] && [ "$is_my_account" = "1" ]; then
      # Color by sync state:
      #   green  = clean + synced     yellow = dirty (uncommitted)
      #   orange = ahead (push)       cyan   = behind (pull)
      #   red    = diverged
      # Suffix: +N (ahead) / -N (behind) / +N/-N (diverged). No suffix when synced.
      git_dirty=$(git -C "$cwd" --no-optional-locks status --porcelain 2>/dev/null)
      ahead=0; behind=0
      if upstream=$(git -C "$cwd" --no-optional-locks rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>/dev/null); then
        counts=$(git -C "$cwd" --no-optional-locks rev-list --left-right --count "HEAD...${upstream}" 2>/dev/null)
        ahead=$(echo "$counts" | awk '{print $1+0}')
        behind=$(echo "$counts" | awk '{print $2+0}')
      fi
      if [ -n "$git_dirty" ]; then
        owner_color="$YELLOW"
      elif [ "$ahead" -gt 0 ] && [ "$behind" -gt 0 ]; then
        owner_color="$RED"
      elif [ "$ahead" -gt 0 ]; then
        owner_color="$ORANGE"
      elif [ "$behind" -gt 0 ]; then
        owner_color="$CYAN"
      else
        owner_color="$GREEN"
      fi
      # Build sync suffix
      sync_suffix=""
      if [ "$ahead" -gt 0 ] && [ "$behind" -gt 0 ]; then
        sync_suffix="${DIM} +${ahead}/-${behind}${RESET}"
      elif [ "$ahead" -gt 0 ]; then
        sync_suffix="${DIM} +${ahead}${RESET}"
      elif [ "$behind" -gt 0 ]; then
        sync_suffix="${DIM} -${behind}${RESET}"
      fi
      loc_part="${owner_color}@${owner}${RESET}${sync_suffix}"
    else
      # No remote — fall back to branch name
      [ -n "$(git -C "$cwd" --no-optional-locks status --porcelain 2>/dev/null)" ] && dirty="${YELLOW}*${RESET}"
      loc_part="${CYAN}${branch}${RESET}${dirty}"
    fi
  else
    base=$(basename "$cwd")
    [ -n "$base" ] && loc_part="${DIM}${base}${RESET}"
  fi
fi

# ── Assemble ──────────────────────────────────────────────────────────────────
# Visible width of a string after stripping ANSI SGR codes (counts UTF-8 chars =
# display columns for our glyphs). Used to pad each row's leading label so every
# row shares the same first-separator column — i.e. the rows line up.
visible_width() {
  local interpreted clean
  interpreted=$(printf '%b' "$1")
  clean=$(printf '%s' "$interpreted" | sed $'s/\033\\[[0-9;]*m//g')
  printf '%s' "$clean" | LC_ALL=en_US.UTF-8 wc -m | tr -d '[:space:]'
}

# Humanize a byte/token count: 1234567 -> 1.2M, 12345 -> 12.3k, 42 -> 42.
human_num() {
  local n=$1
  if   [ "$n" -ge 1000000 ]; then awk "BEGIN{printf \"%.1fM\", $n/1000000}"
  elif [ "$n" -ge 1000 ];    then awk "BEGIN{printf \"%.1fk\", $n/1000}"
  else printf '%s' "$n"
  fi
}

# Row 1 split into an alignable lead (model identity) and the rest of the row.
row1_lead="${model_part}"
row1_rest="${SEP}${ctx_part}"
[ -n "$five_part" ]  && row1_rest="${row1_rest}${SEP}${five_part}"
[ -n "$seven_part" ] && row1_rest="${row1_rest}${SEP}${seven_part}"
[ -n "$cache_part" ] && row1_rest="${row1_rest}${SEP}${cache_part}"
row1_rest="${row1_rest}${SEP}${cost_part}  ${elapsed_part}"
[ -n "$loc_part" ]   && row1_rest="${row1_rest}${SEP}${loc_part}"

# ── Dispatch rows (rows 2–N) ──────────────────────────────────────────────────
#
# Two rendering paths:
#
#   REGISTRY PATH  — ~/.claude/orchestrator-models.json exists.
#                    Iterate models[], skip CLIs not on PATH, cap at 5 rows,
#                    render a lean row per model using the registry's color,
#                    display_name, model_label, rate_limit_5h, and last_file.
#
#   FALLBACK PATH  — registry absent. Render the original hardcoded Codex +
#                    Gemini rows so existing installs keep working with no
#                    config migration required.
#
# The two paths are mutually exclusive. Registry wins when the file exists.
# ─────────────────────────────────────────────────────────────────────────────

REGISTRY="$CLAUDE_DIR/orchestrator-models.json"

if [ -f "$REGISTRY" ] && jq empty "$REGISTRY" 2>/dev/null; then

  # ── REGISTRY PATH ────────────────────────────────────────────────────────
  # Read all model IDs into a newline-separated list (Bash 3.2 compat — no
  # associative arrays; query each field individually per model index).
  # Rows accumulate as (lead,rest) pairs so we can pad leads to a shared width.
  lead_arr=( "$row1_lead" )
  rest_arr=( "$row1_rest" )
  model_ids="$(jq -r '.models[].id' "$REGISTRY" 2>/dev/null)"
  row_count=0
  now_sec=$(date -u +%s)

  while IFS= read -r mid; do
    [ -z "$mid" ] && continue
    [ "$row_count" -ge 8 ] && break

    # Per-model fields
    m_command="$(jq -r --arg id "$mid" '.models[] | select(.id==$id) | .command' "$REGISTRY" 2>/dev/null)"
    m_display="$(jq -r --arg id "$mid" '.models[] | select(.id==$id) | .display_name // .id' "$REGISTRY" 2>/dev/null)"
    m_label="$(jq -r --arg id "$mid"  '.models[] | select(.id==$id) | .model_label // ""' "$REGISTRY" 2>/dev/null)"
    m_cap="$(jq -r --arg id "$mid"    '.models[] | select(.id==$id) | .rate_limit_5h // ""' "$REGISTRY" 2>/dev/null)"
    m_color_hex="$(jq -r --arg id "$mid" '.models[] | select(.id==$id) | .color // ""' "$REGISTRY" 2>/dev/null)"
    m_last_raw="$(jq -r --arg id "$mid"  '.models[] | select(.id==$id) | .last_file' "$REGISTRY" 2>/dev/null)"
    m_probe="$(jq -r --arg id "$mid"     '.models[] | select(.id==$id) | .usage_probe // ""' "$REGISTRY" 2>/dev/null)"

    # Skip if CLI not on PATH
    command -v "$m_command" >/dev/null 2>&1 || continue

    # Expand ~ in last_file path
    m_last="${m_last_raw/#\~/$HOME}"

    # Build ANSI color from hex (#rrggbb) or fall back to white
    m_ansi="${WHITE}"
    if [ -n "$m_color_hex" ] && [ "$m_color_hex" != "null" ]; then
      hex="${m_color_hex#\#}"
      if [ "${#hex}" -eq 6 ]; then
        r_val=$((16#${hex:0:2}))
        g_val=$((16#${hex:2:2}))
        b_val=$((16#${hex:4:2}))
        m_ansi="\033[38;2;${r_val};${g_val};${b_val}m"
      fi
    fi

    # Lead (alignable): prefix + display_name + optional model_label
    m_lead="${MUTED}  ╰  ${RESET}${m_ansi}${BOLD}${m_display}${RESET}"
    if [ -n "$m_label" ] && [ "$m_label" != "null" ]; then
      m_lead="${m_lead} ${MUTED}${m_label}${RESET}"
    fi
    m_rest=""

    # ── Usage segment — real data per provider, selected by usage_probe ──────
    #   codex_sessions  : true rate-limit % + reset, parsed from Codex's own
    #                     session rollouts (~/.codex/sessions/.../rollout-*.jsonl)
    #   volume          : real bytes (≈chars) consumed in the last 5h from logs
    #   hermes_insights : real token total via a periodically-refreshed cache
    #                     (`hermes insights` is ~30s, far too slow to run live)
    #   (unset)         : legacy dispatch-count vs the registry's soft cap
    case "$m_probe" in
      codex_sessions)
        c_newest=$(ls -t "$HOME"/.codex/sessions/*/*/*/rollout-*.jsonl 2>/dev/null | head -1)
        c_pct=""; c_reset=""; c_win=""
        if [ -n "$c_newest" ]; then
          c_line=$(tail -n 400 "$c_newest" 2>/dev/null | grep '"rate_limits"' | tail -1)
          if [ -n "$c_line" ]; then
            c_pct=$(printf '%s' "$c_line"   | jq -r '.payload.rate_limits.primary.used_percent  // empty' 2>/dev/null)
            c_reset=$(printf '%s' "$c_line" | jq -r '.payload.rate_limits.primary.resets_at      // empty' 2>/dev/null)
            c_win=$(printf '%s' "$c_line"   | jq -r '.payload.rate_limits.primary.window_minutes // empty' 2>/dev/null)
          fi
        fi
        if [ -n "$c_pct" ]; then
          c_int=$(printf '%.0f' "$c_pct")
          c_bar=$(make_bar "$c_int" 8)
          c_wl=""
          if   [ -n "$c_win" ] && [ "$c_win" -ge 1440 ] 2>/dev/null; then c_wl="$((c_win/1440))d"
          elif [ -n "$c_win" ] && [ "$c_win" -ge 60 ]   2>/dev/null; then c_wl="$((c_win/60))h"
          elif [ -n "$c_win" ] && [ "$c_win" -gt 0 ]    2>/dev/null; then c_wl="${c_win}m"
          fi
          m_rest="${m_rest}${SEP}"
          [ -n "$c_wl" ] && m_rest="${m_rest}${DIM}${c_wl}${RESET} "
          m_rest="${m_rest}${c_bar} ${WHITE}${c_int}%${RESET}"
          if [ -n "$c_reset" ]; then
            c_win_sec=0; [ -n "$c_win" ] && c_win_sec=$((c_win*60))
            c_eta=$(time_until "$c_reset" "$c_win_sec")
            [ -n "$c_eta" ] && m_rest="${m_rest} ${CYAN}${c_eta}${RESET}"
          fi
        else
          m_rest="${m_rest}${SEP}${DIM}no usage data${RESET}"
        fi
        ;;
      volume)
        vol_5h=0
        cutoff_5h=$(date -u -v-5H +%s 2>/dev/null)
        if [ -n "$cutoff_5h" ] && [ -d "$CLAUDE_DIR/logs" ]; then
          for f in "$CLAUDE_DIR/logs/${mid}"-*.log \
                   "$CLAUDE_DIR/logs/llm-dispatch-${mid}"-*.log; do
            [ -f "$f" ] || continue
            fm=$(stat -f "%m" "$f" 2>/dev/null)
            if [ -n "$fm" ] && [ "$fm" -ge "$cutoff_5h" ]; then
              c=$(wc -c < "$f" 2>/dev/null | tr -d ' ')
              [ -n "$c" ] && vol_5h=$((vol_5h + c))
            fi
          done
        fi
        m_rest="${m_rest}${SEP}${WHITE}$(human_num "$vol_5h")${RESET}${MUTED} chars (5h)${RESET}"
        ;;
      hermes_insights)
        h_cache="$CLAUDE_DIR/hermes-usage-cache"
        h_refresh="$CLAUDE_DIR/scripts/hermes-usage-refresh.sh"
        h_age=99999
        if [ -f "$h_cache" ]; then
          h_mtime=$(stat -f %m "$h_cache" 2>/dev/null || echo 0)
          h_age=$(( $(date +%s) - h_mtime ))
        fi
        # Lazy background refresh when stale (>30 min) — never blocks the render.
        if [ -x "$h_refresh" ] && { [ ! -f "$h_cache" ] || [ "$h_age" -gt 1800 ]; }; then
          "$h_refresh" >/dev/null 2>&1 &
        fi
        h_toks=""; h_wl=""
        [ -f "$h_cache" ] && IFS='|' read -r h_toks h_wl < "$h_cache"
        if [ -n "$h_toks" ] && [ "$h_toks" -gt 0 ] 2>/dev/null; then
          [ -z "$h_wl" ] && h_wl="24h"
          m_rest="${m_rest}${SEP}${WHITE}$(human_num "$h_toks")${RESET}${MUTED} toks (${h_wl})${RESET}"
        else
          m_rest="${m_rest}${SEP}${DIM}usage pending${RESET}"
        fi
        ;;
      *)
        dispatches_5h=0
        cutoff_5h=$(date -u -v-5H +%s 2>/dev/null)
        if [ -n "$cutoff_5h" ] && [ -d "$CLAUDE_DIR/logs" ]; then
          for f in "$CLAUDE_DIR/logs/${mid}"-*.log \
                   "$CLAUDE_DIR/logs/llm-dispatch-${mid}"-*.log; do
            [ -f "$f" ] || continue
            fm=$(stat -f "%m" "$f" 2>/dev/null)
            [ -n "$fm" ] && [ "$fm" -ge "$cutoff_5h" ] && dispatches_5h=$((dispatches_5h+1))
          done
        fi
        if [ -n "$m_cap" ] && [ "$m_cap" != "null" ] && [ "$m_cap" -gt 0 ] 2>/dev/null; then
          d_pct=$(awk "BEGIN{printf \"%d\", ($dispatches_5h/$m_cap)*100 + 0.5}")
          [ "$d_pct" -gt 100 ] && d_pct=100
          d_bar=$(make_bar "$d_pct" 8)
          m_rest="${m_rest}${SEP}${d_bar} ${WHITE}${dispatches_5h}${RESET}${MUTED}/${m_cap}  5h${RESET}"
        else
          m_rest="${m_rest}${SEP}${DIM}${dispatches_5h} dispatches (5h)${RESET}"
        fi
        ;;
    esac

    # Last dispatch info from last_file
    if [ -f "$m_last" ]; then
      m_ts="$(jq -r '.timestamp // empty' "$m_last" 2>/dev/null)"
      m_elapsed="$(jq -r '.elapsed_s // 0' "$m_last" 2>/dev/null)"
      m_status="$(jq -r '.status // "unknown"' "$m_last" 2>/dev/null)"
      m_task="$(jq -r '.task_name // empty' "$m_last" 2>/dev/null)"

      if [ -n "$m_ts" ]; then
        m_ts_sec=$(date -j -u -f "%Y-%m-%dT%H:%M:%SZ" "$m_ts" +%s 2>/dev/null)
        if [ -n "$m_ts_sec" ]; then
          m_age_sec=$((now_sec - m_ts_sec))
          if   [ "$m_age_sec" -lt 60 ];    then m_age_str="${m_age_sec}s ago"
          elif [ "$m_age_sec" -lt 3600 ];  then m_age_str="$((m_age_sec / 60))m ago"
          elif [ "$m_age_sec" -lt 86400 ]; then m_age_str="$((m_age_sec / 3600))h ago"
          else m_age_str="$((m_age_sec / 86400))d ago"
          fi
          if [ "$m_age_sec" -lt 600 ]; then m_age_color="${CYAN}"; else m_age_color="${DIM}"; fi
          m_status_color="${WHITE}"
          [ "$m_status" = "failed" ] && m_status_color="${RED}"
          m_task_str=""
          [ -n "$m_task" ] && m_task_str="${FORE}${m_task}${RESET}  "
          m_rest="${m_rest}${SEP}${DIM}last${RESET}  ${m_task_str}${m_age_color}${m_age_str}${RESET}${MUTED}  ${m_elapsed}s${RESET}"
        fi
      fi
    else
      m_rest="${m_rest}${SEP}${DIM}last${RESET}  ${MUTED}—  idle${RESET}"
    fi

    lead_arr+=( "$m_lead" )
    rest_arr+=( "$m_rest" )
    row_count=$((row_count + 1))
  done <<EOF
$model_ids
EOF

  # Pad every lead to the widest visible lead so the first separator — and the
  # gauge column after it — line up vertically across all rows.
  maxw=0
  vw_arr=()
  for idx in "${!lead_arr[@]}"; do
    w=$(visible_width "${lead_arr[$idx]}")
    vw_arr[$idx]=$w
    [ "$w" -gt "$maxw" ] && maxw=$w
  done
  out=""
  for idx in "${!lead_arr[@]}"; do
    pad=$((maxw - ${vw_arr[$idx]}))
    spaces=""
    [ "$pad" -gt 0 ] && spaces=$(printf "%*s" "$pad" "")
    [ "$idx" -gt 0 ] && out="${out}\n"
    out="${out}${lead_arr[$idx]}${spaces}${rest_arr[$idx]}"
  done

else

  # ── FALLBACK PATH — original hardcoded Codex + Gemini rows ───────────────
  # Preserved verbatim so installs without orchestrator-models.json are unaffected.
  out="${row1_lead}${row1_rest}"

  codex_line=""
  codex_auth_cache="$CLAUDE_DIR/codex-auth-cache.txt"
  codex_last_json="$CLAUDE_DIR/codex-last.json"
  codex_auth_src="$HOME/.codex/auth.json"
  codex_refresh="$CLAUDE_DIR/scripts/codex-refresh-auth-cache.sh"

  # Lazy refresh: regenerate cache when auth.json is newer or cache missing.
  if [ -f "$codex_auth_src" ] && [ -x "$codex_refresh" ]; then
    if [ ! -f "$codex_auth_cache" ] || [ "$codex_auth_src" -nt "$codex_auth_cache" ]; then
      "$codex_refresh" >/dev/null 2>&1 || true
    fi
  fi

  if [ -f "$codex_auth_cache" ]; then
    codex_email=""; codex_plan=""; codex_org=""
    IFS='|' read -r codex_email codex_plan codex_org < "$codex_auth_cache" || true

    case "$codex_email" in
      ""|unknown|missing|error)
        codex_part="${CODEX_GREEN}${BOLD}codex${RESET}${SEP}${RED}✗ not logged in${RESET}"
        ;;
      *)
        codex_part="${CODEX_GREEN}${BOLD}codex${RESET}"
        if [ -n "$codex_plan" ] && [ "$codex_plan" != "unknown" ] && [ "$codex_plan" != "none" ]; then
          codex_part="${CODEX_GREEN}${BOLD}codex ${codex_plan}${RESET}"
        fi

        codex_model=""
        if [ -f "$codex_last_json" ]; then
          codex_model=$(jq -r '.model // empty' "$codex_last_json" 2>/dev/null)
        fi
        if [ -z "$codex_model" ] || [ "$codex_model" = "unknown" ]; then
          codex_model=$(grep -m1 -E '^model[[:space:]]*=' "$HOME/.codex/config.toml" 2>/dev/null | sed 's/.*= *"//; s/".*//')
        fi
        if [ -n "$codex_model" ]; then
          codex_model_color="${DIM}"
          if [ -f "$codex_last_json" ]; then
            ct=$(jq -r '.timestamp // empty' "$codex_last_json" 2>/dev/null)
            if [ -n "$ct" ]; then
              cts=$(date -j -u -f "%Y-%m-%dT%H:%M:%SZ" "$ct" +%s 2>/dev/null)
              if [ -n "$cts" ] && [ "$(( $(date -u +%s) - cts ))" -lt 600 ]; then
                codex_model_color="${CYAN}"
              fi
            fi
          fi
          codex_part="${codex_part} ${DIM}·${RESET} ${codex_model_color}${codex_model}${RESET}"

          if [ -f "$codex_last_json" ]; then
            codex_reasoning=$(jq -r '.reasoning_effort // "none"' "$codex_last_json" 2>/dev/null)
            if [ -n "$codex_reasoning" ] && [ "$codex_reasoning" != "none" ] && [ "$codex_reasoning" != "null" ]; then
              codex_part="${codex_part} ${YELLOW}r:${codex_reasoning}${RESET}"
            fi
          fi
        fi
        ;;
    esac

    codex_cap_5h="${CODEX_DISPATCH_CAP_5H:-50}"
    dispatches_5h=0
    total_toks_5h=0
    if [ -d "$CLAUDE_DIR/logs" ]; then
      cutoff_5h=$(date -u -v-5H +%s 2>/dev/null)
      if [ -n "$cutoff_5h" ]; then
        for f in "$CLAUDE_DIR"/logs/codex-*.log; do
          [ -f "$f" ] || continue
          m=$(stat -f "%m" "$f" 2>/dev/null)
          if [ -n "$m" ] && [ "$m" -ge "$cutoff_5h" ]; then
            dispatches_5h=$((dispatches_5h+1))
            t=$(grep -oE 'tokens=[0-9]+' "$f" 2>/dev/null | tail -1 | cut -d= -f2)
            [ -n "$t" ] && total_toks_5h=$((total_toks_5h + t))
          fi
        done
      fi
    fi
    dispatch_pct=$(awk "BEGIN{printf \"%d\", ($dispatches_5h/$codex_cap_5h)*100 + 0.5}")
    [ "$dispatch_pct" -gt 100 ] && dispatch_pct=100
    dispatch_bar=$(make_bar "$dispatch_pct" 6)
    dispatch_color=$(pct_color "$dispatch_pct")
    if [ "$total_toks_5h" -ge 1000 ]; then
      toks_5h_disp=$(awk "BEGIN{printf \"%.1fk\", $total_toks_5h/1000}")
    else
      toks_5h_disp="$total_toks_5h"
    fi
    codex_part="${codex_part}${SEP}${dispatch_bar} ${dispatch_color}${dispatches_5h}${RESET}${DIM}/~${codex_cap_5h} · ${RESET}${WHITE}${toks_5h_disp}${RESET}${DIM} toks (5h)${RESET}"

    if [ -f "$codex_last_json" ]; then
      codex_ts=$(jq -r '.timestamp // empty' "$codex_last_json" 2>/dev/null)
      codex_tokens=$(jq -r '.tokens // 0' "$codex_last_json" 2>/dev/null)
      codex_elapsed=$(jq -r '.elapsed_s // 0' "$codex_last_json" 2>/dev/null)
      codex_status=$(jq -r '.status // "unknown"' "$codex_last_json" 2>/dev/null)
      codex_task=$(jq -r '.task_name // empty' "$codex_last_json" 2>/dev/null)

      if [ -n "$codex_ts" ]; then
        codex_ts_sec=$(date -j -u -f "%Y-%m-%dT%H:%M:%SZ" "$codex_ts" +%s 2>/dev/null)
        if [ -n "$codex_ts_sec" ]; then
          codex_now_sec=$(date -u +%s)
          codex_age_sec=$((codex_now_sec - codex_ts_sec))
          if   [ "$codex_age_sec" -lt 60 ];    then codex_age_str="${codex_age_sec}s ago"
          elif [ "$codex_age_sec" -lt 3600 ];  then codex_age_str="$((codex_age_sec / 60))m ago"
          elif [ "$codex_age_sec" -lt 86400 ]; then codex_age_str="$((codex_age_sec / 3600))h ago"
          else codex_age_str="$((codex_age_sec / 86400))d ago"
          fi

          if [ "$codex_age_sec" -lt 600 ]; then codex_age_color="${CYAN}"
          else codex_age_color="${DIM}"
          fi

          if [ "$codex_tokens" -ge 1000 ]; then
            codex_tok_disp=$(awk "BEGIN{printf \"%.1fk\", $codex_tokens/1000}")
          else
            codex_tok_disp="$codex_tokens"
          fi

          codex_tok_color="${WHITE}"
          [ "$codex_status" = "failed" ] && codex_tok_color="${RED}"

          codex_task_str=""
          [ -n "$codex_task" ] && codex_task_str="${WHITE}${codex_task}${RESET}${DIM} · ${RESET}"

          codex_part="${codex_part}${SEP}${DIM}last:${RESET} ${codex_task_str}${codex_tok_color}${codex_tok_disp}${RESET} ${DIM}toks · ${RESET}${codex_age_color}${codex_age_str}${RESET}${DIM} · ${codex_elapsed}s${RESET}"
        fi
      fi
    else
      codex_part="${codex_part}${SEP}${DIM}no dispatches yet${RESET}"
    fi

    codex_line="${MUTED}  ╰  ${RESET}${codex_part}"
  fi

  [ -n "$codex_line" ] && out="${out}\n${codex_line}"

  # Gemini row
  gemini_line=""
  gemini_last_json="$CLAUDE_DIR/gemini-last.json"
  gemini_creds="$HOME/.gemini/oauth_creds.json"

  if command -v gemini >/dev/null 2>&1 && [ -f "$gemini_creds" ]; then
    gemini_part="${GEMINI_PURPLE}${BOLD}gemini pro${RESET}"

    gemini_model_cache="$CLAUDE_DIR/gemini-model-cache.txt"
    if [ -f "$gemini_model_cache" ]; then
      gemini_model=$(head -1 "$gemini_model_cache" | tr -d '[:space:]')
      gemini_model_short="${gemini_model#gemini-}"
      gemini_model_color="${DIM}"
      if [ -f "$gemini_last_json" ]; then
        gt=$(jq -r '.timestamp // empty' "$gemini_last_json" 2>/dev/null)
        if [ -n "$gt" ]; then
          gts=$(date -j -u -f "%Y-%m-%dT%H:%M:%SZ" "$gt" +%s 2>/dev/null)
          if [ -n "$gts" ] && [ "$(( $(date -u +%s) - gts ))" -lt 600 ]; then
            gemini_model_color="${CYAN}"
          fi
        fi
      fi
      [ -n "$gemini_model_short" ] && gemini_part="${gemini_part} ${DIM}·${RESET} ${gemini_model_color}${gemini_model_short}${RESET}"
    fi

    gemini_cap_5h="${GEMINI_DISPATCH_CAP_5H:-100}"
    gemini_dispatches_5h=0
    gemini_chars_5h=0
    if [ -d "$CLAUDE_DIR/logs" ]; then
      gemini_cutoff_5h=$(date -u -v-5H +%s 2>/dev/null)
      if [ -n "$gemini_cutoff_5h" ]; then
        for f in "$CLAUDE_DIR"/logs/gemini-*.log; do
          [ -f "$f" ] || continue
          m=$(stat -f "%m" "$f" 2>/dev/null)
          if [ -n "$m" ] && [ "$m" -ge "$gemini_cutoff_5h" ]; then
            gemini_dispatches_5h=$((gemini_dispatches_5h+1))
            c=$(wc -c < "$f" 2>/dev/null | tr -d ' ')
            [ -n "$c" ] && gemini_chars_5h=$((gemini_chars_5h + c))
          fi
        done
      fi
    fi
    gemini_dispatch_pct=$(awk "BEGIN{printf \"%d\", ($gemini_dispatches_5h/$gemini_cap_5h)*100 + 0.5}")
    [ "$gemini_dispatch_pct" -gt 100 ] && gemini_dispatch_pct=100
    gemini_dispatch_bar=$(make_bar "$gemini_dispatch_pct" 6)
    gemini_dispatch_color=$(pct_color "$gemini_dispatch_pct")
    if [ "$gemini_chars_5h" -ge 1000 ]; then
      gemini_chars_5h_disp=$(awk "BEGIN{printf \"%.1fk\", $gemini_chars_5h/1000}")
    else
      gemini_chars_5h_disp="$gemini_chars_5h"
    fi
    gemini_part="${gemini_part}${SEP}${gemini_dispatch_bar} ${gemini_dispatch_color}${gemini_dispatches_5h}${RESET}${DIM}/~${gemini_cap_5h} · ${RESET}${WHITE}${gemini_chars_5h_disp}${RESET}${DIM} chars (5h)${RESET}"

    if [ -f "$gemini_last_json" ]; then
      gemini_ts=$(jq -r '.timestamp // empty' "$gemini_last_json" 2>/dev/null)
      gemini_chars=$(jq -r '.chars_out // 0' "$gemini_last_json" 2>/dev/null)
      gemini_elapsed=$(jq -r '.elapsed_s // 0' "$gemini_last_json" 2>/dev/null)
      gemini_status=$(jq -r '.status // "unknown"' "$gemini_last_json" 2>/dev/null)
      gemini_task=$(jq -r '.task_name // empty' "$gemini_last_json" 2>/dev/null)

      if [ -n "$gemini_ts" ]; then
        gemini_ts_sec=$(date -j -u -f "%Y-%m-%dT%H:%M:%SZ" "$gemini_ts" +%s 2>/dev/null)
        if [ -n "$gemini_ts_sec" ]; then
          gemini_now_sec=$(date -u +%s)
          gemini_age_sec=$((gemini_now_sec - gemini_ts_sec))
          if   [ "$gemini_age_sec" -lt 60 ];    then gemini_age_str="${gemini_age_sec}s ago"
          elif [ "$gemini_age_sec" -lt 3600 ];  then gemini_age_str="$((gemini_age_sec / 60))m ago"
          elif [ "$gemini_age_sec" -lt 86400 ]; then gemini_age_str="$((gemini_age_sec / 3600))h ago"
          else gemini_age_str="$((gemini_age_sec / 86400))d ago"
          fi

          if [ "$gemini_age_sec" -lt 600 ]; then gemini_age_color="${CYAN}"
          else gemini_age_color="${DIM}"
          fi

          if [ "$gemini_chars" -ge 1000 ]; then
            gemini_char_disp=$(awk "BEGIN{printf \"%.1fk\", $gemini_chars/1000}")
          else
            gemini_char_disp="$gemini_chars"
          fi

          gemini_char_color="${WHITE}"
          [ "$gemini_status" = "failed" ] && gemini_char_color="${RED}"

          gemini_task_str=""
          [ -n "$gemini_task" ] && gemini_task_str="${WHITE}${gemini_task}${RESET}${DIM} · ${RESET}"

          gemini_part="${gemini_part}${SEP}${DIM}last:${RESET} ${gemini_task_str}${gemini_char_color}${gemini_char_disp}${RESET} ${DIM}chars · ${RESET}${gemini_age_color}${gemini_age_str}${RESET}${DIM} · ${gemini_elapsed}s${RESET}"
        fi
      fi
    else
      gemini_part="${gemini_part}${SEP}${DIM}no dispatches yet${RESET}"
    fi

    gemini_line="${MUTED}  ╰  ${RESET}${gemini_part}"
  fi

  [ -n "$gemini_line" ] && out="${out}\n${gemini_line}"

fi  # end registry/fallback branch

printf "%b" "$out"
