#!/usr/bin/env bash
# Installer for LLM Orchestrator + Status Line.
#
# Symlinks this repo's files into ~/.claude/ so `git pull` upgrades everything.
# Backs up any existing targets to ~/.claude/backups/pre-install-<ts>/ first.
#
# Usage:
#   ./install.sh              # interactive: prompts per component (recommended)
#   ./install.sh --all        # skip prompts, install everything
#   ./install.sh --minimal    # skip prompts, install statusline only
#   ./install.sh --copy       # copy files instead of symlinking (no auto-upgrade)
#   ./install.sh --uninstall  # remove symlinks, restore backups if any
#   ./install.sh -h|--help    # show this help

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLAUDE_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
BACKUP_DIR="$CLAUDE_DIR/backups/pre-install-$(date +%Y%m%dT%H%M%S)"

MODE="symlink"
PRESET=""   # "all" | "minimal" | ""
DRY_RUN=0   # --dry-run: show the settings.json merge without writing

for arg in "$@"; do
  case "$arg" in
    --copy)      MODE="copy" ;;
    --uninstall) MODE="uninstall" ;;
    --symlink)   MODE="symlink" ;;
    --all)       PRESET="all" ;;
    --minimal)   PRESET="minimal" ;;
    --dry-run)   DRY_RUN=1 ;;
    -h|--help)
      grep -E '^# ' "$0" | sed 's/^# //; s/^#$//'
      exit 0
      ;;
    *)
      echo "error: unknown flag: $arg" >&2
      echo "usage: $0 [--all|--minimal|--symlink|--copy|--uninstall] [--dry-run]" >&2
      exit 2
      ;;
  esac
done

# ---------------------------------------------------------------------------
# Component definitions (Bash 3.2 compatible — no associative arrays).
# Parallel indexed arrays: COMP_NAME, COMP_LABEL, COMP_FILES.
# COMP_FILES entries are colon-separated "src:rel" pairs, space-separated.
# ---------------------------------------------------------------------------

# Index 0: Codex dispatch
COMP_NAME_0="codex"
COMP_LABEL_0="Codex dispatch (/dispatch-codex, scripts, auth-cache refresh)"
COMP_FILES_0="scripts/codex-dispatch.sh:scripts/codex-dispatch.sh scripts/codex-refresh-auth-cache.sh:scripts/codex-refresh-auth-cache.sh commands/dispatch-codex.md:commands/dispatch-codex.md"

# Index 1: Gemini dispatch
COMP_NAME_1="gemini"
COMP_LABEL_1="Gemini dispatch (/dispatch-gemini, scripts, model-cache refresh)"
COMP_FILES_1="scripts/gemini-dispatch.sh:scripts/gemini-dispatch.sh scripts/gemini-refresh-model-cache.sh:scripts/gemini-refresh-model-cache.sh commands/dispatch-gemini.md:commands/dispatch-gemini.md"

# Generic dispatcher + /dispatch command (always installed when codex or gemini is)
# These are added programmatically to ACTIVE_FILES in build_files_list() when any
# dispatch component is selected — no separate prompt needed.
DISPATCH_GENERIC_FILES="scripts/llm-dispatch.sh:scripts/llm-dispatch.sh commands/dispatch.md:commands/dispatch.md"

# Index 2: Budget check
COMP_NAME_2="budget"
COMP_LABEL_2="Budget check + dispatch suggester (/budget-check, auto-budget + dispatch-suggester hooks)"
COMP_FILES_2="commands/budget-check.md:commands/budget-check.md hooks/auto-budget-check.js:hooks/auto-budget-check.js hooks/dispatch-suggester.js:hooks/dispatch-suggester.js hooks/lib/dispatch-classifier.js:hooks/lib/dispatch-classifier.js"

# Index 3: Execute-at-reset
COMP_NAME_3="execute_at_reset"
COMP_LABEL_3="Execute-at-reset (/execute-at-reset command)"
COMP_FILES_3="commands/execute-at-reset.md:commands/execute-at-reset.md"

# Index 4: RuFlo routing
COMP_NAME_4="ruflo"
COMP_LABEL_4="RuFlo model routing (PreToolUse hook, inline keyword heuristics, no external CLI)"
COMP_FILES_4="hooks/ruflo-model-enforcer.js:hooks/ruflo-model-enforcer.js"

# Index 5: Log rotation
COMP_NAME_5="logrotate"
COMP_LABEL_5="Log rotation (rotate-logs.sh + weekly-maintenance hook)"
COMP_FILES_5="scripts/rotate-logs.sh:scripts/rotate-logs.sh hooks/weekly-maintenance.js:hooks/weekly-maintenance.js"

COMP_COUNT=6

# Statusline files — always installed (no prompt).
STATUSLINE_FILES="statusline.sh:statusline.sh scripts/hermes-usage-refresh.sh:scripts/hermes-usage-refresh.sh"

# Shared hook libraries — installed whenever ANY hook component is selected.
# All hooks require hook-utils; ruflo additionally requires classifier.
HOOK_LIB_FILES="hooks/lib/classifier.js:hooks/lib/classifier.js hooks/lib/hook-utils.js:hooks/lib/hook-utils.js"

# Shared script libraries — installed whenever the generic dispatcher is.
SCRIPT_LIB_FILES="scripts/lib/resolve-args.py:scripts/lib/resolve-args.py scripts/lib/validate-registry.py:scripts/lib/validate-registry.py"

# Install doctor + /check-orchestrator — always installed (the diagnostic gate).
DOCTOR_FILES="scripts/check-install.sh:scripts/check-install.sh commands/check-orchestrator.md:commands/check-orchestrator.md"

# /why-routed command — installed with the RuFlo routing component.
WHY_ROUTED_FILES="commands/why-routed.md:commands/why-routed.md"

# ---------------------------------------------------------------------------
# Prompt helper — asks "Install X? [Y/n]" and sets the answer variable.
# Usage: prompt_yes VARNAME "label"
# ---------------------------------------------------------------------------
prompt_yes() {
  local varname="$1"
  local label="$2"
  local answer
  printf "Install %s? [Y/n] " "$label"
  read -r answer </dev/tty
  case "${answer:-y}" in
    [Yy]*) eval "${varname}=1" ;;
    *)     eval "${varname}=0" ;;
  esac
}

# ---------------------------------------------------------------------------
# Decide which components to install based on preset / interactive prompts.
# Sets INSTALL_0 .. INSTALL_5 to 1 (yes) or 0 (no).
# ---------------------------------------------------------------------------
decide_components() {
  local i=0
  while [ "$i" -lt "$COMP_COUNT" ]; do
    eval "local label=\"\$COMP_LABEL_${i}\""
    case "$PRESET" in
      all)
        eval "INSTALL_${i}=1"
        ;;
      minimal)
        eval "INSTALL_${i}=0"
        ;;
      "")
        eval "prompt_yes INSTALL_${i} \"\$label\""
        ;;
    esac
    i=$(( i + 1 ))
  done
}

# ---------------------------------------------------------------------------
# Build the active FILES list from chosen components.
# ---------------------------------------------------------------------------
build_files_list() {
  # Always include statusline + install doctor.
  ACTIVE_FILES="$STATUSLINE_FILES $DOCTOR_FILES"

  local i=0
  while [ "$i" -lt "$COMP_COUNT" ]; do
    eval "local chosen=\$INSTALL_${i}"
    if [ "${chosen:-0}" -eq 1 ]; then
      eval "local cfiles=\"\$COMP_FILES_${i}\""
      ACTIVE_FILES="$ACTIVE_FILES $cfiles"
    fi
    i=$(( i + 1 ))
  done

  # Shared hook libraries whenever any hook component (budget/ruflo/logrotate) is selected.
  if [ "${INSTALL_2:-0}" -eq 1 ] || [ "${INSTALL_4:-0}" -eq 1 ] || [ "${INSTALL_5:-0}" -eq 1 ]; then
    ACTIVE_FILES="$ACTIVE_FILES $HOOK_LIB_FILES"
  fi

  # /why-routed ships with the RuFlo routing component.
  if [ "${INSTALL_4:-0}" -eq 1 ]; then
    ACTIVE_FILES="$ACTIVE_FILES $WHY_ROUTED_FILES"
  fi

  # Generic dispatcher + /dispatch command + script libs whenever codex or gemini is selected.
  if [ "${INSTALL_0:-0}" -eq 1 ] || [ "${INSTALL_1:-0}" -eq 1 ]; then
    ACTIVE_FILES="$ACTIVE_FILES $DISPATCH_GENERIC_FILES $SCRIPT_LIB_FILES"
  fi
}

# ---------------------------------------------------------------------------
# Dependency check.
# ---------------------------------------------------------------------------
check_deps() {
  local missing=()
  command -v jq     >/dev/null 2>&1 || missing+=("jq (brew install jq)")
  command -v node   >/dev/null 2>&1 || missing+=("node (brew install node)")
  command -v python3 >/dev/null 2>&1 || missing+=("python3")
  if [ "${#missing[@]}" -gt 0 ]; then
    echo "warning: missing required dependencies:"
    for m in "${missing[@]}"; do echo "    - $m"; done
    echo "Install them and re-run ./install.sh"
    exit 1
  fi

  if ! command -v codex >/dev/null 2>&1; then
    echo "info: codex CLI not found — /dispatch-codex + Codex statusline row will be inactive."
    echo "  Install: brew install codex (requires ChatGPT Plus/Pro/Enterprise)"
  fi
  if ! command -v gemini >/dev/null 2>&1; then
    echo "info: gemini CLI not found — /dispatch-gemini + Gemini statusline row will be inactive."
    echo "  Install: npm install -g @google/gemini-cli, then run 'gemini' to OAuth"
  fi
}

# ---------------------------------------------------------------------------
# Install files from ACTIVE_FILES.
# ---------------------------------------------------------------------------
install_files() {
  echo "-> Installing to $CLAUDE_DIR (mode: $MODE)"

  mkdir -p "$CLAUDE_DIR/scripts/lib" "$CLAUDE_DIR/commands" "$CLAUDE_DIR/hooks/lib"

  local backed_up=0
  for entry in $ACTIVE_FILES; do
    local src="${entry%%:*}"
    local rel="${entry##*:}"
    local src_path="$REPO_DIR/$src"
    local tgt_path="$CLAUDE_DIR/$rel"

    # Ensure the target's parent directory exists (e.g. hooks/lib, scripts/lib).
    mkdir -p "$(dirname "$tgt_path")"

    # Back up if target exists and isn't already our symlink.
    if [ -e "$tgt_path" ] || [ -L "$tgt_path" ]; then
      if [ -L "$tgt_path" ] && [ "$(readlink "$tgt_path")" = "$src_path" ]; then
        : # already our symlink, skip backup
      else
        if [ "$backed_up" -eq 0 ]; then
          mkdir -p "$BACKUP_DIR"
          echo "-> Backing up existing files to $BACKUP_DIR"
          backed_up=1
        fi
        local backup_target="$BACKUP_DIR/$rel"
        mkdir -p "$(dirname "$backup_target")"
        mv "$tgt_path" "$backup_target"
      fi
    fi

    case "$MODE" in
      symlink) ln -sf "$src_path" "$tgt_path" ;;
      copy)    cp "$src_path" "$tgt_path" ;;
    esac
    echo "  ok $rel"
  done

  chmod +x "$CLAUDE_DIR/statusline.sh" "$CLAUDE_DIR/scripts/"*.sh 2>/dev/null || true
  chmod +x "$CLAUDE_DIR/scripts/lib/"*.py 2>/dev/null || true
}

# ---------------------------------------------------------------------------
# Uninstall: walk the full set of all known files.
# ---------------------------------------------------------------------------
uninstall_files() {
  local all_files="$STATUSLINE_FILES $COMP_FILES_0 $COMP_FILES_1 $COMP_FILES_2 $COMP_FILES_3 $COMP_FILES_4 $COMP_FILES_5 $DISPATCH_GENERIC_FILES $HOOK_LIB_FILES $SCRIPT_LIB_FILES $DOCTOR_FILES $WHY_ROUTED_FILES"
  echo "-> Uninstalling from $CLAUDE_DIR"
  for entry in $all_files; do
    local rel="${entry##*:}"
    local tgt_path="$CLAUDE_DIR/$rel"
    if [ -L "$tgt_path" ]; then
      rm "$tgt_path"
      echo "  removed symlink: $rel"
    fi
  done

  local latest
  latest="$(ls -1t "$CLAUDE_DIR/backups" 2>/dev/null | grep -m1 '^pre-install-' || true)"
  if [ -n "$latest" ]; then
    echo ""
    echo "info: found backup: $CLAUDE_DIR/backups/$latest"
    echo "  Restore manually with: cp -R \"$CLAUDE_DIR/backups/$latest/\"* \"$CLAUDE_DIR/\""
  fi
}

# ---------------------------------------------------------------------------
# Model wizard — builds ~/.claude/orchestrator-models.json interactively.
# Only runs when the codex or gemini dispatch component was installed.
# Bash 3.2 compatible: no associative arrays. Accumulates JSON fragments into
# a temp file, then merges with jq at the end.
# ---------------------------------------------------------------------------

# Autodetect a binary path; prints the path or empty string.
_autodetect_bin() {
  local bin="$1"
  command -v "$bin" 2>/dev/null || true
}

# Read a value from stdin with a default. Reads from /dev/tty.
# Usage: _prompt_field "Prompt text" "default" VARNAME
_prompt_field() {
  local prompt="$1"
  local default="$2"
  local varname="$3"
  local answer
  if [ -n "$default" ] && [ "$default" != "-" ]; then
    printf "%s [%s]: " "$prompt" "$default"
  else
    printf "%s: " "$prompt"
  fi
  read -r answer </dev/tty
  if [ -z "$answer" ] && [ -n "$default" ] && [ "$default" != "-" ]; then
    answer="$default"
  fi
  eval "${varname}=\"\$answer\""
}

# Emit one JSON model object from args. Each field is passed as a positional.
# $1=id $2=display_name $3=model_label $4=command $5=args_template
# $6=rate_limit_5h (or empty) $7=color $8=last_file
_emit_model_json() {
  local mid="$1" disp="$2" mlabel="$3" mcmd="$4" margs="$5"
  local mcap="$6" mcol="$7" mlast="$8"
  python3 - <<PY
import json
obj = {
    "id":            "$mid",
    "display_name":  "$disp",
    "model_label":   "$mlabel",
    "command":       "$mcmd",
    "args_template": "$margs",
    "color":         "$mcol",
    "last_file":     "$mlast",
}
cap = "$mcap"
if cap.strip().isdigit():
    obj["rate_limit_5h"] = int(cap)
print(json.dumps(obj, indent=2))
PY
}

run_model_wizard() {
  # The registry is ALWAYS written (the statusline + /dispatch depend on it).
  # It is decoupled from which dispatch component was selected: detected
  # codex/gemini binaries are added with sensible defaults so the statusline
  # rows and /dispatch work out of the box.
  REGISTRY_FILE="$CLAUDE_DIR/orchestrator-models.json"
  MODELS_TMP="$(mktemp /tmp/orchestrator-models-XXXXXX.txt)"
  trap 'rm -f "$MODELS_TMP"' EXIT

  echo ""
  echo "─────────────────────────────────────────"
  echo "Model registry: $REGISTRY_FILE"
  echo "─────────────────────────────────────────"

  # Back up existing registry if present
  if [ -f "$REGISTRY_FILE" ]; then
    mkdir -p "$BACKUP_DIR"
    cp "$REGISTRY_FILE" "$BACKUP_DIR/orchestrator-models.json"
    echo "info: backed up existing registry to $BACKUP_DIR/orchestrator-models.json"
  fi

  if [ -n "$PRESET" ]; then
    # ── Non-interactive: auto-detect codex / gemini and add with defaults ────
    echo "Auto-detecting models (non-interactive)…"
    local cbin gbin
    cbin="$(_autodetect_bin codex)"
    if [ -n "$cbin" ]; then
      _emit_model_json "codex" "codex plus" "gpt-5.4" "$cbin" \
        "exec {prompt_text}" "50" "#10a37f" "$CLAUDE_DIR/codex-last.json" >> "$MODELS_TMP"
      echo "  + codex ($cbin)"
    fi
    gbin="$(_autodetect_bin gemini)"
    if [ -n "$gbin" ]; then
      _emit_model_json "gemini" "gemini pro" "3.1-pro-preview" "$gbin" \
        "--yolo -m gemini-3.1-pro-preview -p {prompt_text}" "100" "#9c5df7" "$CLAUDE_DIR/gemini-last.json" >> "$MODELS_TMP"
      echo "  + gemini ($gbin)"
    fi
  else
    # ── Interactive ──────────────────────────────────────────────────────────
    echo "Models the statusline + /dispatch will know about."
    echo "Press Enter to accept defaults. Decline a model to skip it."
    echo ""

    codex_default_bin="$(_autodetect_bin codex)"
    local add_codex
    printf "Add codex? [Y/n]: "; read -r add_codex </dev/tty
    case "${add_codex:-y}" in
      [Yy]*)
        _prompt_field "  Path to codex binary" "${codex_default_bin:-codex}" codex_bin
        _prompt_field "  Display name"         "codex plus"                   codex_disp
        _prompt_field "  Model label"          "gpt-5.4"                      codex_mlabel
        _prompt_field "  5h rate limit"        "50"                           codex_cap
        # Sandbox bypass is NOT baked into the registry — use /dispatch-codex
        # (CODEX_BYPASS_SANDBOX=1) if you need it.
        _emit_model_json \
          "codex" "$codex_disp" "$codex_mlabel" \
          "$codex_bin" "exec {prompt_text}" \
          "$codex_cap" "#10a37f" "$CLAUDE_DIR/codex-last.json" \
          >> "$MODELS_TMP"
        ;;
    esac

    gemini_default_bin="$(_autodetect_bin gemini)"
    local add_gemini
    printf "Add gemini? [Y/n]: "; read -r add_gemini </dev/tty
    case "${add_gemini:-y}" in
      [Yy]*)
        _prompt_field "  Path to gemini binary" "${gemini_default_bin:-gemini}" gemini_bin
        _prompt_field "  Display name"          "gemini pro"                    gemini_disp
        _prompt_field "  Model label"           "3.1-pro-preview"               gemini_mlabel
        _prompt_field "  5h rate limit"         "100"                           gemini_cap
        _emit_model_json \
          "gemini" "$gemini_disp" "$gemini_mlabel" \
          "$gemini_bin" "--yolo -m gemini-3.1-pro-preview -p {prompt_text}" \
          "$gemini_cap" "#9c5df7" "$CLAUDE_DIR/gemini-last.json" \
          >> "$MODELS_TMP"
        ;;
    esac

    while true; do
      local add_more
      printf "Add another model? [y/N]: "; read -r add_more </dev/tty
      case "${add_more:-n}" in
        [Yy]*) ;;
        *) break ;;
      esac

      local xid xdisp xlabel xcmd xargs xcap xcol xlast
      _prompt_field "  Model ID (e.g. qwen, ollama, llm)" "" xid
      [ -z "$xid" ] && echo "  (skipped — no ID given)" && continue

      xbin_default="$(_autodetect_bin "$xid")"
      _prompt_field "  Path to binary" "${xbin_default:-$xid}" xcmd
      _prompt_field "  Display name"   "$xid"                   xdisp
      _prompt_field "  Model label"    ""                        xlabel
      echo "  Args template — placeholders: {prompt_file} {prompt_text} {output_file}."
      echo "  Example for 'llm':    run {prompt_file}"
      echo "  Example inline:       -p {prompt_text}"
      _prompt_field "  Args template" "{prompt_file}" xargs
      _prompt_field "  5h rate limit (blank = no bar)" "" xcap
      _prompt_field "  Color (#rrggbb, blank = white)"  "" xcol
      [ -z "$xcol" ] && xcol="#e6e6e6"
      xlast="$CLAUDE_DIR/${xid}-last.json"
      _emit_model_json \
        "$xid" "$xdisp" "$xlabel" "$xcmd" "$xargs" "$xcap" "$xcol" "$xlast" \
        >> "$MODELS_TMP"
    done
  fi

  # ── Always write a valid registry (empty models array if nothing added) ──
  if [ -s "$MODELS_TMP" ]; then
    jq -s 'map(.) | unique_by(.id) | {version: 1, dispatch_default: (.[0].id // "codex"), models: .}' "$MODELS_TMP" \
      > "$REGISTRY_FILE"
  else
    printf '{\n  "version": 1,\n  "dispatch_default": "codex",\n  "models": []\n}\n' > "$REGISTRY_FILE"
  fi
  echo "-> Wrote model registry: $REGISTRY_FILE"
  jq -r '.models[] | "   \(.id)  \(.command)"' "$REGISTRY_FILE" 2>/dev/null || true

  rm -f "$MODELS_TMP"
}

# ---------------------------------------------------------------------------
# Build the list of hook specs to ensure, based on installed components.
# Echoes a JSON array of { event, matcher, command }.
# ---------------------------------------------------------------------------
build_hook_specs() {
  local specs='[]'
  # $4 = match substring (script basename) used for idempotent dedup, so an
  # existing registration with an absolute path isn't duplicated by our tilde one.
  _add() {
    specs="$(jq -c --arg e "$1" --arg m "$2" --arg c "$3" --arg k "$4" \
      '. + [{event:$e, matcher:$m, command:$c, match:$k}]' <<<"$specs")"
  }
  [ "${INSTALL_2:-0}" -eq 1 ] && _add "UserPromptSubmit" "" "node $CLAUDE_DIR/hooks/auto-budget-check.js" "auto-budget-check.js"
  [ "${INSTALL_2:-0}" -eq 1 ] && _add "UserPromptSubmit" "" "node $CLAUDE_DIR/hooks/dispatch-suggester.js" "dispatch-suggester.js"
  [ "${INSTALL_4:-0}" -eq 1 ] && _add "PreToolUse" "Agent" "node $CLAUDE_DIR/hooks/ruflo-model-enforcer.js" "ruflo-model-enforcer.js"
  [ "${INSTALL_5:-0}" -eq 1 ] && _add "SessionStart" "" "node $CLAUDE_DIR/hooks/weekly-maintenance.js" "weekly-maintenance.js"
  printf '%s' "$specs"
}

# Fallback: print the snippet for manual merge (used only if jq merge can't run).
print_settings_snippet() {
  echo ""
  echo "Merge this into ~/.claude/settings.json manually (see examples/settings.json):"
  cat "$REPO_DIR/examples/settings.json"
}

# ---------------------------------------------------------------------------
# Merge the statusLine + hook registrations into ~/.claude/settings.json using
# jq. Idempotent (re-running does not duplicate entries), preserves unrelated
# settings and other hooks (e.g. a Bash-matcher PreToolUse hook), backs up the
# existing file, and writes atomically. Honors --dry-run.
# ---------------------------------------------------------------------------
merge_settings() {
  local SETTINGS="$CLAUDE_DIR/settings.json"
  local specs sl input merged
  specs="$(build_hook_specs)"
  sl="$(jq -nc --arg cmd "bash $CLAUDE_DIR/statusline.sh" '{type:"command",command:$cmd,padding:2,refreshInterval:10}')"

  # jq program: set statusLine (only if not already pointing at statusline.sh),
  # then fold in each hook spec idempotently.
  # Dedup is by $match (script basename, substring) so an existing registration
  # using an absolute path is recognized and not duplicated by our tilde path.
  local prog='
    def ensure($event; $matcher; $command; $match):
      .hooks = (.hooks // {})
      | .hooks[$event] = (.hooks[$event] // [])
      | if (any(.hooks[$event][];
                ((.matcher // "") == $matcher)
                and (any((.hooks // [])[]; (.command // "") | contains($match)))))
        then .
        else
          (.hooks[$event] | map((.matcher // "") == $matcher) | index(true)) as $gi
          | if $gi == null
            then .hooks[$event] += [ (if $matcher == ""
                  then {hooks:[{type:"command",command:$command}]}
                  else {matcher:$matcher, hooks:[{type:"command",command:$command}]} end) ]
            else .hooks[$event][$gi].hooks += [{type:"command",command:$command}]
            end
        end;
    ( if (.statusLine.command // "" | test("statusline\\.sh")) then . else .statusLine = $sl end )
    | reduce $specs[] as $s (.; ensure($s.event; $s.matcher; $s.command; $s.match))
  '

  echo ""
  echo "─────────────────────────────────────────"
  echo "Wiring settings.json: $SETTINGS"
  echo "─────────────────────────────────────────"

  if [ -f "$SETTINGS" ]; then
    if ! jq empty "$SETTINGS" 2>/dev/null; then
      echo "warning: $SETTINGS is not valid JSON — refusing to merge (won't clobber it)."
      print_settings_snippet
      return
    fi
    input="$(cat "$SETTINGS")"
  else
    input="{}"
  fi

  if ! merged="$(jq --argjson specs "$specs" --argjson sl "$sl" "$prog" <<<"$input")"; then
    echo "warning: jq merge failed — falling back to a manual snippet."
    print_settings_snippet
    return
  fi

  if [ "$DRY_RUN" -eq 1 ]; then
    echo "(--dry-run) merged settings.json preview — NOT written:"
    echo "$merged" | jq .
    return
  fi

  if [ -f "$SETTINGS" ]; then
    mkdir -p "$BACKUP_DIR"
    cp "$SETTINGS" "$BACKUP_DIR/settings.json"
    echo "info: backed up settings.json to $BACKUP_DIR/settings.json"
  fi

  local tmp
  tmp="$(mktemp)"
  if echo "$merged" | jq . > "$tmp" && mv "$tmp" "$SETTINGS"; then
    echo "-> Merged statusLine + hook registrations into $SETTINGS"
  else
    rm -f "$tmp"
    echo "warning: failed to write $SETTINGS"
    print_settings_snippet
    return
  fi

  # Post-merge verification: confirm every installed hook is registered (matched
  # by script basename so absolute- or tilde-path registrations both count).
  local missing=0 k
  while IFS= read -r k; do
    [ -z "$k" ] && continue
    if ! jq -e --arg k "$k" '[.. | objects | .command? // empty] | any(contains($k))' "$SETTINGS" >/dev/null; then
      echo "warning: hook not registered after merge: $k"
      missing=1
    fi
  done < <(jq -r '.[].match' <<<"$specs")
  [ "$missing" -eq 0 ] && echo "-> Verified: all installed hooks are registered."

  echo ""
  echo "If Claude Code is already running, restart it to load the new statusline"
  echo "and hook registrations."
}

# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------
case "$MODE" in
  symlink|copy)
    check_deps

    echo ""
    echo "LLM Orchestrator + Status Line installer"
    echo "The statusline is always installed. Choose which optional components to add."
    echo ""

    decide_components
    build_files_list
    install_files
    run_model_wizard
    merge_settings
    echo ""
    echo "Install complete."
    # Final self-check: confirm the live install is actually wired up.
    if [ "$DRY_RUN" -eq 0 ] && [ -x "$CLAUDE_DIR/scripts/check-install.sh" ]; then
      echo ""
      "$CLAUDE_DIR/scripts/check-install.sh" || true
    fi
    ;;
  uninstall)
    uninstall_files
    echo ""
    echo "Uninstall complete. Don't forget to remove the statusLine / hooks"
    echo "sections from ~/.claude/settings.json."
    ;;
esac
