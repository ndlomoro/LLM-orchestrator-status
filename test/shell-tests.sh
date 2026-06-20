#!/usr/bin/env bash
# Shell-side tests: the generic dispatcher (incl. injection rejection) and the
# install self-check integration. No framework — a tiny assert harness.
#
# Run: bash test/shell-tests.sh   (from repo root)

set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); printf '  \033[32mPASS\033[0m %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); printf '  \033[31mFAIL\033[0m %s\n' "$1"; }
check() { if eval "$2"; then ok "$1"; else bad "$1 — failed: $2"; fi; }

TMPROOT="$(mktemp -d "${TMPDIR:-/tmp}/orch-shtest-XXXXXX")"
trap 'rm -rf "$TMPROOT"' EXIT

# ── Dispatcher tests ──────────────────────────────────────────────────────────
echo "Dispatcher (llm-dispatch.sh):"

DH="$TMPROOT/disp-home"
mkdir -p "$DH/.claude"
BIN="$TMPROOT/bin"; mkdir -p "$BIN"

# Stub CLI: echoes its args, exits with $STUB_RC (default 0).
cat > "$BIN/stubcli" <<'SH'
#!/usr/bin/env bash
echo "stubcli invoked with: $*"
exit "${STUB_RC:-0}"
SH
chmod +x "$BIN/stubcli"

SPEC="$TMPROOT/spec.txt"; echo "hello task body" > "$SPEC"

write_registry() {
  cat > "$DH/.claude/orchestrator-models.json" <<JSON
{ "version": 1, "models": [
  { "id": "stub", "command": "stubcli", "args_template": "$1", "last_file": "~/.claude/stub-last.json" }
] }
JSON
}

# 1. Happy path: resolves args, runs CLI, writes valid last_file, exit 0.
write_registry "run {prompt_file}"
PATH="$BIN:$PATH" HOME="$DH" bash "$REPO_DIR/scripts/llm-dispatch.sh" stub "$SPEC" mytask >/dev/null 2>&1
RC=$?
check "exit 0 on success" "[ $RC -eq 0 ]"
check "last_file written" "[ -f \"$DH/.claude/stub-last.json\" ]"
check "last_file status=success" "[ \"\$(jq -r .status \"$DH/.claude/stub-last.json\")\" = success ]"
check "last_file exit_code=0" "[ \"\$(jq -r .exit_code \"$DH/.claude/stub-last.json\")\" = 0 ]"
check "last_file has task_name" "[ \"\$(jq -r .task_name \"$DH/.claude/stub-last.json\")\" = mytask ]"

# 2. Exit-code passthrough: stub exits 3 -> dispatcher exits 3, status failed.
write_registry "run {prompt_file}"
PATH="$BIN:$PATH" HOME="$DH" STUB_RC=3 bash "$REPO_DIR/scripts/llm-dispatch.sh" stub "$SPEC" failtask >/dev/null 2>&1
RC=$?
check "exit code propagates (3)" "[ $RC -eq 3 ]"
check "last_file status=failed" "[ \"\$(jq -r .status \"$DH/.claude/stub-last.json\")\" = failed ]"

# 3. {prompt_text} substitution: stub receives file CONTENTS, not the path.
write_registry "send {prompt_text}"
OUTFILE="$TMPROOT/text-out.txt"
PATH="$BIN:$PATH" HOME="$DH" bash "$REPO_DIR/scripts/llm-dispatch.sh" stub "$SPEC" texttask > "$OUTFILE" 2>&1
check "{prompt_text} passes file contents" "grep -q 'hello task body' \"$OUTFILE\""

# 4. Injection rejection: hostile args_template must NOT execute, dispatcher fails.
SENTINEL="$TMPROOT/pwned"
write_registry "run; touch $SENTINEL"
PATH="$BIN:$PATH" HOME="$DH" bash "$REPO_DIR/scripts/llm-dispatch.sh" stub "$SPEC" eviltask >/dev/null 2>&1
RC=$?
check "injection template rejected (nonzero exit)" "[ $RC -ne 0 ]"
check "injection did NOT execute (no sentinel file)" "[ ! -e \"$SENTINEL\" ]"

# 5. Missing model id -> nonzero, helpful error.
write_registry "run {prompt_file}"
PATH="$BIN:$PATH" HOME="$DH" bash "$REPO_DIR/scripts/llm-dispatch.sh" nope "$SPEC" >/dev/null 2>&1
check "unknown model id fails" "[ $? -ne 0 ]"

# ── Install self-check integration ────────────────────────────────────────────
echo "Install self-check (install.sh --all -> doctor):"

IH="$TMPROOT/install-home"
mkdir -p "$IH"
HOME="$IH" bash "$REPO_DIR/install.sh" --all >/dev/null 2>&1
check "statusline symlink resolves" "[ -e \"$IH/.claude/statusline.sh\" ]"
check "ruflo hook installed" "[ -e \"$IH/.claude/hooks/ruflo-model-enforcer.js\" ]"
check "hook-utils lib installed" "[ -e \"$IH/.claude/hooks/lib/hook-utils.js\" ]"
check "classifier lib installed" "[ -e \"$IH/.claude/hooks/lib/classifier.js\" ]"
check "resolve-args lib installed" "[ -e \"$IH/.claude/scripts/lib/resolve-args.py\" ]"
check "registry created" "[ -f \"$IH/.claude/orchestrator-models.json\" ]"
check "registry valid" "python3 \"$REPO_DIR/scripts/lib/validate-registry.py\" \"$IH/.claude/orchestrator-models.json\" >/dev/null"
check "UserPromptSubmit registered" "jq -e '.hooks.UserPromptSubmit // [] | any((.hooks//[]) | any(.command|test(\"auto-budget-check\")))' \"$IH/.claude/settings.json\" >/dev/null"
check "PreToolUse Agent matcher registered" "jq -e '.hooks.PreToolUse // [] | any(.matcher==\"Agent\" and ((.hooks//[]) | any(.command|test(\"ruflo-model-enforcer\"))))' \"$IH/.claude/settings.json\" >/dev/null"
check "SessionStart registered" "jq -e '.hooks.SessionStart // [] | any((.hooks//[]) | any(.command|test(\"weekly-maintenance\")))' \"$IH/.claude/settings.json\" >/dev/null"
# The doctor itself should pass (exit 0) against a fresh install (warnings ok).
HOME="$IH" bash "$IH/.claude/scripts/check-install.sh" --quiet >/dev/null 2>&1
check "doctor exits 0 on fresh install" "[ $? -eq 0 ]"

# ── Summary ───────────────────────────────────────────────────────────────────
printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
