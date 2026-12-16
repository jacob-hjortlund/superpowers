#!/usr/bin/env bash
# End-to-end deterministic verification & regression tests for Superpowers
# multi-harness orchestration (config/models.json, model-registry.mjs,
# lib/harness-common.sh, dispatch-worker.sh, peer-review.sh, recursion guards).
#
# Runs completely offline in an isolated mock PATH — zero live LLM API calls
# and zero dependency on real agy/claude/codex binaries being installed.
set -euo pipefail

# Sanitize inherited auth/account and git repo env overrides so tests are deterministic.
unset SUPERPOWERS_CLAUDE_ACCOUNT SUPERPOWERS_MODELS_CONFIG SUPERPOWERS_ALLOW_CLAUDE_ENV_AUTH
unset CLAUDE_CONFIG_DIR ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN CLAUDE_CODE_OAUTH_TOKEN
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
REGISTRY="$REPO_ROOT/scripts/model-registry.mjs"
COMMON_LIB="$REPO_ROOT/scripts/lib/harness-common.sh"
DISPATCH="$REPO_ROOT/scripts/dispatch-worker.sh"
PEER_REVIEW="$REPO_ROOT/scripts/peer-review.sh"
SESSION_START="$REPO_ROOT/hooks/session-start"

FAILURES=0
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/superpowers-mh-test.XXXXXX")"
cleanup() {
  rm -rf "$TEST_ROOT"
}
trap cleanup EXIT

pass() {
  printf '  [PASS] %s\n' "$1"
}

fail() {
  printf '  [FAIL] %s\n' "$1" >&2
  FAILURES=$((FAILURES + 1))
}

assert_contains() {
  local desc="$1" haystack="$2" needle="$3"
  if [[ "$haystack" == *"$needle"* ]]; then
    pass "$desc"
  else
    fail "$desc (missing: $needle)"
    printf '    actual:\n%s\n' "$haystack" | sed 's/^/      /' >&2
  fi
}

assert_not_contains() {
  local desc="$1" haystack="$2" needle="$3"
  if [[ "$haystack" != *"$needle"* ]]; then
    pass "$desc"
  else
    fail "$desc (unexpectedly contained: $needle)"
  fi
}

make_mock_env() {
  local name="$1"
  local bin_dir="$TEST_ROOT/mock-$name/bin"
  local log_dir="$TEST_ROOT/mock-$name/logs"
  mkdir -p "$bin_dir" "$log_dir"
  printf '%s\t%s\n' "$bin_dir" "$log_dir"
}

build_isolated_path() {
  local mock_bin="$1"
  local wrapper_dir="$TEST_ROOT/base-bin"
  if [[ ! -d "$wrapper_dir" ]]; then
    mkdir -p "$wrapper_dir"
    for tool in bash sh env cat grep sed head tail tr wc rm mv mkdir touch mktemp dirname basename git node sleep kill cp; do
      local resolved
      resolved="$(command -v "$tool" || true)"
      if [[ -n "$resolved" ]]; then
        ln -sf "$resolved" "$wrapper_dir/$tool"
      fi
    done
  fi
  printf '%s:%s' "$mock_bin" "$wrapper_dir"
}

write_mock_cli() {
  local path="$1"
  local body="$2"
  printf '#!/usr/bin/env bash\nset -euo pipefail\n%s\n' "$body" >"$path"
  chmod +x "$path"
}

init_temp_repo() {
  local dir="$1"
  mkdir -p "$dir"
  git -C "$dir" init -q
  git -C "$dir" config user.email "test@example.com"
  git -C "$dir" config user.name "Test"
  printf 'initial\n' >"$dir/app.txt"
  git -C "$dir" add app.txt
  git -C "$dir" commit -q -m "init"
}

echo "Superpowers Multi-Harness Verification Suite"

# ---------------------------------------------------------------------------
# 1. Executable bits & syntax checks
# ---------------------------------------------------------------------------
for script in "$REGISTRY" "$DISPATCH" "$PEER_REVIEW"; do
  if [[ -x "$script" ]]; then
    pass "$(basename "$script") is executable"
  else
    fail "$(basename "$script") is executable"
  fi
done

for sh_script in "$COMMON_LIB" "$DISPATCH" "$PEER_REVIEW" "$SESSION_START"; do
  if bash -n "$sh_script"; then
    pass "$(basename "$sh_script") passes bash -n syntax check"
  else
    fail "$(basename "$sh_script") passes bash -n syntax check"
  fi
done

# ---------------------------------------------------------------------------
# 2. Isolated registry schema, --check, routing, validation, and plans
# ---------------------------------------------------------------------------
IFS=$'\t' read -r full_bin full_logs <<<"$(make_mock_env full-plan)"
for cli in agy claude codex; do
  write_mock_cli "$full_bin/$cli" 'echo ok'
done
ISO_FULL_PATH="$(build_isolated_path "$full_bin")"

check_out="$(PATH="$ISO_FULL_PATH" node "$REGISTRY" --check --skip-auth 2>&1)"
assert_contains "model-registry --check validates schema v1 in isolated PATH" "$check_out" "schema v1 OK"
assert_contains "model-registry --check lists claude default account cc" "$check_out" "default account: cc"

route_agy="$(PATH="$ISO_FULL_PATH" node "$REGISTRY" route standard_multi_file_tdd --self agy)"
assert_contains "routing defaults standard TDD to self=agy (gemini-4-neon-high)" "$route_agy" $'agy\tdefault\tstandard\tgemini-4-neon-high'

route_claude="$(PATH="$ISO_FULL_PATH" node "$REGISTRY" route standard_multi_file_tdd --self claude)"
assert_contains "routing defaults standard TDD to self=claude (cc, opus, high)" "$route_claude" $'claude\tcc\tstandard\topus\thigh'

route_codex="$(PATH="$ISO_FULL_PATH" node "$REGISTRY" route standard_multi_file_tdd --self codex)"
assert_contains "routing defaults standard TDD to self=codex (gpt-6.3-astra, high)" "$route_codex" $'codex\tdefault\tstandard\tgpt-6.3-astra\thigh'

worker_plan="$(PATH="$ISO_FULL_PATH" node "$REGISTRY" plan-worker claude deep)"
assert_contains "plan-worker claude deep starts on cc:fable (xhigh)" "$worker_plan" $'claude\tcc\tclaude\tfable\txhigh'
assert_contains "plan-worker claude deep includes Level 1 opus fallback" "$worker_plan" $'claude\tcc\tclaude\topus\thigh'
assert_contains "plan-worker claude deep includes Level 2 standard account fallback" "$worker_plan" $'claude\tstandard\tclaude\topus\txhigh\t-\taccount-fallback'
assert_contains "plan-worker claude deep includes Level 3 codex harness fallback" "$worker_plan" $'codex\tdefault\tcodex\tgpt-6.3-astra\txhigh\t-\tharness-fallback'

std_plan="$(PATH="$ISO_FULL_PATH" node "$REGISTRY" plan-worker claude@standard deep)"
first_std_line="$(printf '%s\n' "$std_plan" | head -n 1)"
assert_contains "plan-worker claude@standard starts on standard account (no CLAUDE_CONFIG_DIR)" "$first_std_line" $'claude\tstandard\tclaude\topus\txhigh\t-\tprimary'

env_std_plan="$(SUPERPOWERS_CLAUDE_ACCOUNT=standard PATH="$ISO_FULL_PATH" node "$REGISTRY" plan-worker claude deep)"
first_env_std="$(printf '%s\n' "$env_std_plan" | head -n 1)"
assert_contains "SUPERPOWERS_CLAUDE_ACCOUNT=standard selects standard account" "$first_env_std" $'claude\tstandard\tclaude\topus\txhigh\t-\tprimary'

# Explicit model tier inference & account restrictions
agy_explicit_plan="$(PATH="$ISO_FULL_PATH" node "$REGISTRY" plan-worker agy gemini-4-neon-xhigh --strict-model)"
assert_contains "explicit agy deep model preserves deep tier on Claude fallback (fable:xhigh)" "$agy_explicit_plan" $'claude\tcc\tclaude\tfable\txhigh'
assert_contains "explicit agy deep model preserves deep tier on Codex fallback (gpt-6.3-astra:xhigh)" "$agy_explicit_plan" $'codex\tdefault\tcodex\tgpt-6.3-astra\txhigh'

for bad_case in \
  "codex@typo standard" \
  "claude@ deep" \
  "claude@standard fable" \
  "claude@nope deep"; do
  bad_rc=0
  # shellcheck disable=SC2086
  PATH="$ISO_FULL_PATH" node "$REGISTRY" plan-worker $bad_case >/dev/null 2>&1 || bad_rc=$?
  if [[ "$bad_rc" -eq 2 ]]; then
    pass "plan-worker rejects invalid spec: $bad_case (exit 2)"
  else
    fail "plan-worker expected exit 2 for '$bad_case', got $bad_rc"
  fi
done

# Schema validation rejects broken config
BAD_CFG="$TEST_ROOT/bad-models.json"
cat >"$BAD_CFG" <<'EOF'
{
  "version": 1,
  "fallback_order": ["claude", "bogus_harness"],
  "harnesses": {
    "agy": { "cli": "agy", "models": { "fast": "a", "standard": "b", "deep": "c", "review": "d" } },
    "claude": {
      "cli": "claude",
      "default_account": "cc",
      "fallback_accounts": ["cc", "ghost"],
      "accounts": {
        "cc": {
          "models": { "fast": "s", "standard": "o", "deep": "f", "review": "f" },
          "effort": { "standard": null }
        }
      }
    },
    "codex": { "cli": "codex", "models": { "fast": "a", "standard": "b", "deep": "c", "review": "d" } }
  },
  "routing": {}
}
EOF
bad_cfg_rc=0
bad_cfg_err="$(SUPERPOWERS_MODELS_CONFIG="$BAD_CFG" PATH="$ISO_FULL_PATH" node "$REGISTRY" --check --skip-auth 2>&1)" || bad_cfg_rc=$?
if [[ "$bad_cfg_rc" -ne 0 ]]; then
  pass "model-registry rejects invalid fallback_order, fallback_accounts, effort, and empty routing"
else
  fail "model-registry unexpectedly accepted malformed config"
fi
assert_contains "malformed config error names unknown fallback_order harness" "$bad_cfg_err" "bogus_harness"
assert_contains "malformed config error names unknown fallback_accounts entry" "$bad_cfg_err" "ghost"
assert_contains "malformed config error rejects empty routing" "$bad_cfg_err" "routing must be a non-empty object"

# plan-peer NEVER cross-harness duplicates for ANY of the 3 harnesses
peer_plan_claude="$(PATH="$ISO_FULL_PATH" node "$REGISTRY" plan-peer claude)"
assert_contains "plan-peer claude includes cc:fable and standard:opus" "$peer_plan_claude" $'claude\tstandard\tclaude\topus\thigh\t-\taccount-fallback'
assert_not_contains "plan-peer claude NEVER duplicates codex" "$peer_plan_claude" $'codex\t'
assert_not_contains "plan-peer claude NEVER duplicates agy" "$peer_plan_claude" $'agy\t'

peer_plan_agy="$(PATH="$ISO_FULL_PATH" node "$REGISTRY" plan-peer agy)"
assert_not_contains "plan-peer agy NEVER duplicates claude" "$peer_plan_agy" $'claude\t'
assert_not_contains "plan-peer agy NEVER duplicates codex" "$peer_plan_agy" $'codex\t'

peer_plan_codex="$(PATH="$ISO_FULL_PATH" node "$REGISTRY" plan-peer codex)"
assert_not_contains "plan-peer codex NEVER duplicates claude" "$peer_plan_codex" $'claude\t'
assert_not_contains "plan-peer codex NEVER duplicates agy" "$peer_plan_codex" $'agy\t'

# plan-peer --effort overrides review effort for claude/codex and maps agy model suffix
peer_claude_max="$(PATH="$ISO_FULL_PATH" node "$REGISTRY" plan-peer claude --effort max)"
assert_contains "plan-peer claude --effort max overrides primary cc:fable effort to max" "$peer_claude_max" $'claude\tcc\tclaude\tfable\tmax\t'
assert_contains "plan-peer claude --effort max overrides fallback cc:opus effort to max" "$peer_claude_max" $'claude\tcc\tclaude\topus\tmax\t'
assert_contains "plan-peer claude --effort max overrides account-fallback standard:opus effort to max" "$peer_claude_max" $'claude\tstandard\tclaude\topus\tmax\t-\taccount-fallback'

peer_codex_xhigh="$(PATH="$ISO_FULL_PATH" node "$REGISTRY" plan-peer codex --effort xhigh)"
assert_contains "plan-peer codex --effort xhigh overrides primary gpt-6.3-astra effort to xhigh" "$peer_codex_xhigh" $'codex\tdefault\tcodex\tgpt-6.3-astra\txhigh\t-\tprimary'
assert_contains "plan-peer codex --effort xhigh overrides fallback gpt-6.2-sol effort to xhigh" "$peer_codex_xhigh" $'codex\tdefault\tcodex\tgpt-6.2-sol\txhigh\t-\tmodel-fallback'

peer_agy_high="$(PATH="$ISO_FULL_PATH" node "$REGISTRY" plan-peer agy --effort high)"
first_agy_high="$(printf '%s\n' "$peer_agy_high" | head -n 1)"
assert_contains "plan-peer agy --effort high maps to gemini-4-neon-high with effort=-" "$first_agy_high" $'agy\tdefault\tagy\tgemini-4-neon-high\t-\t-\tprimary'
assert_contains "plan-peer agy --effort high walks gemini-4-neon-high fallback chain" "$peer_agy_high" $'agy\tdefault\tagy\tgemini-4-neon-medium\t-\t-\tmodel-fallback'

peer_agy_med="$(PATH="$ISO_FULL_PATH" node "$REGISTRY" plan-peer agy --effort medium)"
first_agy_med="$(printf '%s\n' "$peer_agy_med" | head -n 1)"
assert_contains "plan-peer agy --effort medium maps to gemini-4-neon-medium with effort=-" "$first_agy_med" $'agy\tdefault\tagy\tgemini-4-neon-medium\t-\t-\tprimary'

agy_max_err="$TEST_ROOT/agy-max.err"
peer_agy_max="$(PATH="$ISO_FULL_PATH" node "$REGISTRY" plan-peer agy --effort max 2>"$agy_max_err")"
first_agy_max="$(printf '%s\n' "$peer_agy_max" | head -n 1)"
assert_contains "plan-peer agy --effort max clamps to highest configured variant gemini-4-neon-xhigh" "$first_agy_max" $'agy\tdefault\tagy\tgemini-4-neon-xhigh\t-\t-\tprimary'
assert_contains "plan-peer agy --effort max logs clamping note on stderr" "$(cat "$agy_max_err")" "gemini-4-neon-xhigh"

agy_low_err="$TEST_ROOT/agy-low.err"
peer_agy_low="$(PATH="$ISO_FULL_PATH" node "$REGISTRY" plan-peer agy --effort low 2>"$agy_low_err")"
first_agy_low="$(printf '%s\n' "$peer_agy_low" | head -n 1)"
assert_contains "plan-peer agy --effort low clamps to lowest configured variant gemini-4-neon-medium" "$first_agy_low" $'agy\tdefault\tagy\tgemini-4-neon-medium\t-\t-\tprimary'
assert_contains "plan-peer agy --effort low logs clamping note on stderr" "$(cat "$agy_low_err")" "gemini-4-neon-medium"

bad_eff_reg_rc=0
PATH="$ISO_FULL_PATH" node "$REGISTRY" plan-peer claude --effort bogus >/dev/null 2>&1 || bad_eff_reg_rc=$?
if [[ "$bad_eff_reg_rc" -eq 2 ]]; then
  pass "plan-peer rejects invalid --effort bogus (exit 2)"
else
  fail "plan-peer expected exit 2 for --effort bogus, got $bad_eff_reg_rc"
fi

# ---------------------------------------------------------------------------
# 3. dispatch-worker.sh --dry-run, exit-code propagation, & stdin prompt
# ---------------------------------------------------------------------------
PROMPT_FILE="$TEST_ROOT/sample-prompt.md"
printf 'Implement feature X with TDD.\n' >"$PROMPT_FILE"

dry_agy="$(PATH="$ISO_FULL_PATH" "$DISPATCH" --dry-run agy standard "$PROMPT_FILE")"
assert_contains "dispatch --dry-run agy uses --sandbox --model gemini-4-neon-high" "$dry_agy" 'agy -p "$FULL_PROMPT" --sandbox --model gemini-4-neon-high'

dry_claude_cc="$(PATH="$ISO_FULL_PATH" "$DISPATCH" --dry-run claude deep "$PROMPT_FILE")"
assert_contains "dispatch --dry-run claude isolates OAuth env and sets cc CLAUDE_CONFIG_DIR" "$dry_claude_cc" '-u ANTHROPIC_API_KEY -u ANTHROPIC_AUTH_TOKEN -u CLAUDE_CODE_OAUTH_TOKEN CLAUDE_CONFIG_DIR='

dry_claude_std="$(PATH="$ISO_FULL_PATH" "$DISPATCH" --dry-run claude@standard standard "$PROMPT_FILE")"
assert_contains "dispatch --dry-run claude@standard unsets CLAUDE_CONFIG_DIR" "$dry_claude_std" '-u CLAUDE_CONFIG_DIR claude -p "$FULL_PROMPT" --model opus --effort high'

dry_codex="$(PATH="$ISO_FULL_PATH" "$DISPATCH" --dry-run codex standard "$PROMPT_FILE")"
assert_contains "dispatch --dry-run codex uses workspace-write + -- separator" "$dry_codex" 'codex exec --sandbox workspace-write -m gpt-6.3-astra -c model_reasoning_effort=high -- "$FULL_PROMPT"'

# Exit code 2 propagates directly from model-registry (no misleading secondary error)
bad_disp_rc=0
bad_disp_err="$(PATH="$ISO_FULL_PATH" "$DISPATCH" --dry-run bogus standard "$PROMPT_FILE" 2>&1)" || bad_disp_rc=$?
if [[ "$bad_disp_rc" -eq 2 ]]; then
  pass "dispatch-worker preserves node exit 2 on invalid harness"
else
  fail "dispatch-worker expected exit 2 on invalid harness, got $bad_disp_rc"
fi
assert_not_contains "dispatch-worker does not print misleading secondary error" "$bad_disp_err" "no dispatch attempts available"

# Stdin prompt (-) + --no-fallback / --strict-model / --strict-account flags
dry_stdin="$(printf 'Prompt via stdin\n' | PATH="$ISO_FULL_PATH" "$DISPATCH" --dry-run --no-fallback claude deep -)"
assert_contains "dispatch --dry-run supports stdin prompt (-) with --no-fallback (1 candidate)" "$dry_stdin" "attempt_plan (1 candidate(s))"

dry_strict_acct="$(PATH="$ISO_FULL_PATH" "$DISPATCH" --dry-run --strict-account claude deep "$PROMPT_FILE")"
assert_not_contains "dispatch --strict-account excludes standard account fallback" "$dry_strict_acct" "[account-fallback]"

dry_strict_model="$(PATH="$ISO_FULL_PATH" "$DISPATCH" --dry-run --strict-model claude deep "$PROMPT_FILE")"
assert_not_contains "dispatch --strict-model excludes same-account model downgrade" "$dry_strict_model" "[model-fallback]"

# ---------------------------------------------------------------------------
# 4. dispatch-worker.sh mocked execution, real Fable regex, OAuth isolation,
#    SIGPIPE large-output safety, false-positive resistance, & content-aware dirty guard
# ---------------------------------------------------------------------------
IFS=$'\t' read -r fb_bin fb_logs <<<"$(make_mock_env fallback)"

write_mock_cli "$fb_bin/claude" "
model=\"\"
prompt=\"\"
prev=\"\"
for arg in \"\$@\"; do
  if [[ \"\$prev\" == \"--model\" ]]; then model=\"\$arg\"; fi
  if [[ \"\$prev\" == \"-p\" ]]; then prompt=\"\$arg\"; fi
  prev=\"\$arg\"
done
printf 'model=%s cfg=%s key=%s tok=%s oauth=%s subagent=%s\n' \
  \"\$model\" \"\${CLAUDE_CONFIG_DIR:-UNSET}\" \"\${ANTHROPIC_API_KEY:-UNSET}\" \
  \"\${ANTHROPIC_AUTH_TOKEN:-UNSET}\" \"\${CLAUDE_CODE_OAUTH_TOKEN:-UNSET}\" \
  \"\${SUPERPOWERS_SUBAGENT:-UNSET}\" >> \"$fb_logs/claude.log\"
if [[ \"\$model\" == \"fable\" ]]; then
  # Real Claude Fable limit message on STDOUT (not stderr!)
  echo \"You've hit your Fable limit · resets Dec 15, 2am (Europe/Stockholm). Switch to another model to continue.\"
  exit 1
fi
printf 'CLAUDE_OK model=%s cfg=%s key=%s tok=%s oauth=%s subagent=%s has_guard=%s has_commit_handoff=%s\n' \
  \"\$model\" \"\${CLAUDE_CONFIG_DIR:-UNSET}\" \"\${ANTHROPIC_API_KEY:-UNSET}\" \
  \"\${ANTHROPIC_AUTH_TOKEN:-UNSET}\" \"\${CLAUDE_CODE_OAUTH_TOKEN:-UNSET}\" \
  \"\${SUPERPOWERS_SUBAGENT:-UNSET}\" \
  \"\$(printf '%s' \"\$prompt\" | grep -q '\[SUPERPOWERS LEAF WORKER\]' && echo yes || echo no)\" \
  \"\$(printf '%s' \"\$prompt\" | grep -q 'COMMIT_NEEDED' && echo yes || echo no)\"
"
write_mock_cli "$fb_bin/codex" 'printf "CODEX_OK args=%s subagent=%s\n" "$*" "${SUPERPOWERS_SUBAGENT:-UNSET}"'
write_mock_cli "$fb_bin/agy" 'printf "AGY_OK args=%s subagent=%s\n" "$*" "${SUPERPOWERS_SUBAGENT:-UNSET}"'
ISO_FB_PATH="$(build_isolated_path "$fb_bin")"

# Real Fable limit message on stdout triggers Level 1 fallback -> opus, AND inherited API key/tokens are stripped!
lvl1_out="$(ANTHROPIC_API_KEY=sk-poison ANTHROPIC_AUTH_TOKEN=tok-poison CLAUDE_CODE_OAUTH_TOKEN=oauth-poison PATH="$ISO_FB_PATH" "$DISPATCH" claude deep "$PROMPT_FILE" 2>"$fb_logs/lvl1.err")"
assert_contains "dispatch catches real 'hit your Fable limit' message on stdout -> falls back to cc:opus" "$lvl1_out" "CLAUDE_OK model=opus"
assert_contains "dispatch strips inherited ANTHROPIC_API_KEY/AUTH_TOKEN/OAUTH_TOKEN for OAuth isolation" "$lvl1_out" "key=UNSET tok=UNSET oauth=UNSET"
assert_contains "dispatch prepends leaf-worker guardrail and COMMIT_NEEDED handoff" "$lvl1_out" "subagent=1 has_guard=yes has_commit_handoff=yes"

# Explicit claude@standard unsets inherited CLAUDE_CONFIG_DIR
std_out="$(CLAUDE_CONFIG_DIR="/tmp/should-be-unset" PATH="$ISO_FB_PATH" "$DISPATCH" claude@standard standard "$PROMPT_FILE" 2>"$fb_logs/std.err")"
assert_contains "dispatch claude@standard unsets inherited CLAUDE_CONFIG_DIR" "$std_out" "cfg=UNSET"

# Level 2 auth failover skips remaining models on failed-auth cc account
IFS=$'\t' read -r auth_bin auth_logs <<<"$(make_mock_env auth-failover)"
write_mock_cli "$auth_bin/claude" "
printf 'cfg=%s args=%s\n' \"\${CLAUDE_CONFIG_DIR:-UNSET}\" \"\$*\" >> \"$auth_logs/calls.log\"
if [[ -n \"\${CLAUDE_CONFIG_DIR:-}\" ]]; then
  echo 'Error: not logged in (401 unauthorized)' >&2
  exit 1
fi
echo 'STANDARD_ACCOUNT_OK'
"
ISO_AUTH_PATH="$(build_isolated_path "$auth_bin")"
lvl2_out="$(PATH="$ISO_AUTH_PATH" "$DISPATCH" claude deep "$PROMPT_FILE" 2>"$auth_logs/lvl2.err")"
assert_contains "dispatch Level 2 auth failover moves cc -> standard account" "$lvl2_out" "STANDARD_ACCOUNT_OK"
cc_call_count="$(grep -c '.claude-5x' "$auth_logs/calls.log" || true)"
if [[ "$cc_call_count" -eq 1 ]]; then
  pass "dispatch Level 2 skipped remaining models on failed-auth cc account (1 call, not 4)"
else
  fail "dispatch Level 2 called failed-auth cc account $cc_call_count times (expected 1)"
fi

# Level 3 cross-harness failover: missing claude CLI -> codex:deep
IFS=$'\t' read -r l3_bin l3_logs <<<"$(make_mock_env level3)"
write_mock_cli "$l3_bin/codex" 'echo "CODEX_FALLBACK_OK $*"'
ISO_L3_PATH="$(build_isolated_path "$l3_bin")"
lvl3_out="$(PATH="$ISO_L3_PATH" "$DISPATCH" claude deep "$PROMPT_FILE" 2>"$l3_logs/lvl3.err")"
assert_contains "dispatch Level 3 missing claude CLI falls back to codex:deep (gpt-6.3-astra:xhigh)" "$lvl3_out" "CODEX_FALLBACK_OK exec --sandbox workspace-write -m gpt-6.3-astra -c model_reasoning_effort=xhigh"

# Live 3-level quota exhaustion cascade: claude exhausted -> codex succeeds
IFS=$'\t' read -r l3q_bin l3q_logs <<<"$(make_mock_env level3-quota)"
write_mock_cli "$l3q_bin/claude" 'echo "API Error: 429 rate limit exceeded" >&2; exit 1'
write_mock_cli "$l3q_bin/codex" 'echo "CODEX_QUOTA_FAILOVER_OK"'
ISO_L3Q_PATH="$(build_isolated_path "$l3q_bin")"
l3q_out="$(PATH="$ISO_L3Q_PATH" "$DISPATCH" claude deep "$PROMPT_FILE" 2>"$l3q_logs/l3q.err")"
assert_contains "dispatch live quota exhaustion cascades claude -> codex" "$l3q_out" "CODEX_QUOTA_FAILOVER_OK"

# SIGPIPE regression test: 429 on line 1 followed by 250 KB of stderr noise STILL triggers fallback!
IFS=$'\t' read -r pipe_bin pipe_logs <<<"$(make_mock_env sigpipe)"
write_mock_cli "$pipe_bin/claude" '
echo "API Error: 429 rate limit exceeded" >&2
node -e "process.stderr.write(\"x\".repeat(260000) + \"\n\")"
exit 1
'
write_mock_cli "$pipe_bin/codex" 'echo "SIGPIPE_SAFE_FALLBACK_OK"'
ISO_PIPE_PATH="$(build_isolated_path "$pipe_bin")"
pipe_out="$(PATH="$ISO_PIPE_PATH" "$DISPATCH" claude deep "$PROMPT_FILE" 2>"$pipe_logs/pipe.err")"
assert_contains "dispatch handles >250KB diagnostic stderr without pipefail SIGPIPE" "$pipe_out" "SIGPIPE_SAFE_FALLBACK_OK"

# False-positive resistance: stdout mentioning authentication/capacity/ModelLoader/usage limit banner + unrelated failure must NOT fall back!
IFS=$'\t' read -r fp_bin fp_logs <<<"$(make_mock_env false-pos)"
write_mock_cli "$fp_bin/claude" "
echo call >> \"$fp_logs/count\"
echo 'user: review authentication UI, capacity planning, and add usage limit banner'
echo 'ModelLoader: file not found in src/models.ts'
echo 'fatal: invalid flag --bogus' >&2
exit 2
"
write_mock_cli "$fp_bin/codex" 'echo "SHOULD_NOT_RUN"'
ISO_FP_PATH="$(build_isolated_path "$fp_bin")"
fp_rc=0
PATH="$ISO_FP_PATH" "$DISPATCH" claude deep "$PROMPT_FILE" >"$fp_logs/out" 2>"$fp_logs/err" || fp_rc=$?
fp_calls="$(wc -l <"$fp_logs/count" | tr -d ' ')"
if [[ "$fp_rc" -eq 2 && "$fp_calls" -eq 1 ]]; then
  pass "dispatch does NOT false-positive on generic authentication/capacity/ModelLoader output (exit 2, 1 attempt)"
else
  fail "dispatch false-positived on generic output (rc=$fp_rc attempts=$fp_calls)"
fi

# Empty stdout on exit 0 is treated as a failure
IFS=$'\t' read -r empty_bin empty_logs <<<"$(make_mock_env empty-worker)"
write_mock_cli "$empty_bin/claude" 'printf "   \n\t\n"; exit 0'
ISO_EMPTY_PATH="$(build_isolated_path "$empty_bin")"
empty_rc=0
PATH="$ISO_EMPTY_PATH" "$DISPATCH" --no-fallback claude standard "$PROMPT_FILE" >"$empty_logs/out" 2>"$empty_logs/err" || empty_rc=$?
if [[ "$empty_rc" -ne 0 ]]; then
  pass "dispatch rejects whitespace-only stdout on exit 0"
else
  fail "dispatch unexpectedly accepted empty/whitespace-only worker stdout"
fi

# Content-aware dirty working-tree guard tests (Critical #1!)
# (a) ALREADY-DIRTY file modified further -> exit 75!
DIRTY_REPO="$TEST_ROOT/dirty-repo"
init_temp_repo "$DIRTY_REPO"
echo "pre-existing uncommitted line" >>"$DIRTY_REPO/app.txt"

IFS=$'\t' read -r dirty_bin dirty_logs <<<"$(make_mock_env dirty-already)"
write_mock_cli "$dirty_bin/claude" '
echo "partial worker edit on already-dirty file" >> app.txt
echo "Error 429: rate limit exceeded" >&2
exit 1
'
write_mock_cli "$dirty_bin/codex" 'echo "MUST_NOT_RETRY"'
ISO_DIRTY_PATH="$(build_isolated_path "$dirty_bin")"
dirty_rc=0
(cd "$DIRTY_REPO" && PATH="$ISO_DIRTY_PATH" "$DISPATCH" claude deep "$PROMPT_FILE") >"$dirty_logs/out" 2>"$dirty_logs/err" || dirty_rc=$?
if [[ "$dirty_rc" -eq 75 ]]; then
  pass "dirty-tree guard catches further edits to an ALREADY-MODIFIED file (exit 75)"
else
  fail "dirty-tree guard missed edit to already-modified file (got rc=$dirty_rc, expected 75)"
fi

# (b) Untracked file added inside ALREADY-UNTRACKED directory -> exit 75!
UNTRACKED_REPO="$TEST_ROOT/untracked-repo"
init_temp_repo "$UNTRACKED_REPO"
mkdir -p "$UNTRACKED_REPO/scratchdir"
echo "existing untracked" >"$UNTRACKED_REPO/scratchdir/a.txt"
IFS=$'\t' read -r untr_bin untr_logs <<<"$(make_mock_env dirty-untracked)"
write_mock_cli "$untr_bin/claude" '
echo "second untracked file" > scratchdir/b.txt
echo "usage_limit_reached" >&2
exit 1
'
ISO_UNTR_PATH="$(build_isolated_path "$untr_bin")"
untr_rc=0
(cd "$UNTRACKED_REPO" && PATH="$ISO_UNTR_PATH" "$DISPATCH" claude deep "$PROMPT_FILE") >"$untr_logs/out" 2>"$untr_logs/err" || untr_rc=$?
if [[ "$untr_rc" -eq 75 ]]; then
  pass "dirty-tree guard catches new file inside already-untracked directory (exit 75)"
else
  fail "dirty-tree guard missed file inside already-untracked directory (got rc=$untr_rc)"
fi

# (c) HEAD commit created before quota limit + --no-fallback (1 attempt) -> STILL exit 75!
HEAD_REPO="$TEST_ROOT/head-repo"
init_temp_repo "$HEAD_REPO"
IFS=$'\t' read -r head_bin head_logs <<<"$(make_mock_env dirty-head)"
write_mock_cli "$head_bin/claude" '
echo "committed partial work" >> app.txt
git add app.txt
git commit -q -m "partial"
echo "API Error: 429 rate limit exceeded" >&2
exit 1
'
ISO_HEAD_PATH="$(build_isolated_path "$head_bin")"
head_rc=0
(cd "$HEAD_REPO" && PATH="$ISO_HEAD_PATH" "$DISPATCH" --no-fallback claude deep "$PROMPT_FILE") >"$head_logs/out" 2>"$head_logs/err" || head_rc=$?
if [[ "$head_rc" -eq 75 ]]; then
  pass "dirty-tree guard catches HEAD commit change even under --no-fallback (exit 75)"
else
  fail "dirty-tree guard missed HEAD commit change under --no-fallback (got rc=$head_rc)"
fi

# (d) dispatch-worker auto-excludes .tmp/ for BOTH relative AND absolute prompt paths in external repos
TMP_DISP_REPO="$TEST_ROOT/tmp-disp-repo"
init_temp_repo "$TMP_DISP_REPO"
mkdir -p "$TMP_DISP_REPO/.tmp"
printf 'Do task\n' >"$TMP_DISP_REPO/.tmp/worker-prompt.md"
(cd "$TMP_DISP_REPO" && PATH="$ISO_FB_PATH" "$DISPATCH" codex standard "$TMP_DISP_REPO/.tmp/worker-prompt.md" >/dev/null 2>&1)
if [[ -z "$(git -C "$TMP_DISP_REPO" status --porcelain)" ]]; then
  pass "dispatch-worker ensures .tmp/ is git-excluded even for absolute prompt paths"
else
  fail "dispatch-worker left .tmp/ untracked for absolute prompt path: $(git -C "$TMP_DISP_REPO" status --porcelain)"
fi

# (e) dirty-tree guard works repo-wide even when dispatched from a repository subdirectory!
SUB_REPO="$TEST_ROOT/sub-repo"
init_temp_repo "$SUB_REPO"
mkdir -p "$SUB_REPO/sub" "$SUB_REPO/other"
echo "orig" >"$SUB_REPO/other/untracked.txt"
IFS=$'\t' read -r sub_bin sub_logs <<<"$(make_mock_env dirty-sub)"
write_mock_cli "$sub_bin/claude" '
echo "modified from subdir" >> ../other/untracked.txt
echo "API Error: 429 rate limit exceeded" >&2
exit 1
'
ISO_SUB_PATH="$(build_isolated_path "$sub_bin")"
sub_rc=0
(cd "$SUB_REPO/sub" && PATH="$ISO_SUB_PATH" "$DISPATCH" claude deep "$PROMPT_FILE") >"$sub_logs/out" 2>"$sub_logs/err" || sub_rc=$?
if [[ "$sub_rc" -eq 75 ]]; then
  pass "dirty-tree guard catches untracked-file edits outside cwd when run from repo subdirectory (exit 75)"
else
  fail "dirty-tree guard missed sibling untracked edit from subdir (got rc=$sub_rc)"
fi

# ---------------------------------------------------------------------------
# 5. peer-review.sh --dry-run, headless read-only Claude flags, true staged
#    blindness, stdout error capture, --init, --out-dir . safety, & exit codes
# ---------------------------------------------------------------------------
dry_pr_agy="$(PATH="$ISO_FULL_PATH" "$PEER_REVIEW" --dry-run --exclude agy "$PROMPT_FILE")"
assert_contains "peer-review uses Claude --safe-mode --permission-mode dontAsk with read-only tool allow/disallow (including Agent and git --output denial)" "$dry_pr_agy" 'claude --safe-mode --permission-mode dontAsk --no-session-persistence --disallowedTools "Edit,Write,NotebookEdit,Agent,Bash(git diff *--output*),Bash(git log *--output*),Bash(git show *--output*)" --allowedTools "Read,Grep,Glob,Bash(git diff:*)'
assert_not_contains "peer-review NEVER uses claude --bare" "$dry_pr_agy" " --bare "
assert_not_contains "peer-review NEVER uses claude --permission-mode plan" "$dry_pr_agy" "--permission-mode plan"
assert_contains "peer-review uses codex --sandbox read-only --ephemeral -o + -- separator" "$dry_pr_agy" 'codex exec --sandbox read-only --ephemeral -m gpt-6.3-astra -c model_reasoning_effort=high -o .tmp/review-codex.md -- "$REVIEW_PROMPT"'

dry_pr_claude="$(PATH="$ISO_FULL_PATH" "$PEER_REVIEW" --dry-run --exclude claude "$PROMPT_FILE")"
assert_contains "peer-review --exclude claude launches agy peer" "$dry_pr_claude" 'agy -p "$AGY_READONLY_PROMPT" --sandbox --model gemini-4-neon-xhigh'
assert_not_contains "peer-review NEVER uses --mode plan for agy" "$dry_pr_claude" "--mode plan"

# --help documents --effort and --add-dir
pr_help="$(PATH="$ISO_FULL_PATH" "$PEER_REVIEW" --help)"
assert_contains "peer-review --help documents --effort" "$pr_help" "--effort"
assert_contains "peer-review --help documents --add-dir" "$pr_help" "--add-dir"

# --dry-run with --effort and repeatable --add-dir across all three --exclude values
SIBLING_A="$TEST_ROOT/sibling-a"
SIBLING_B="$TEST_ROOT/sibling with space"
mkdir -p "$SIBLING_A" "$SIBLING_B"
SIBLING_A_REAL="$(cd "$SIBLING_A" && pwd -P)"
SIBLING_B_REAL="$(cd "$SIBLING_B" && pwd -P)"
SIBLING_B_ESCAPED="$(printf '%q' "$SIBLING_B_REAL")"

# (a) --exclude agy (peers: claude + codex) with --effort max and duplicate/relative --add-dir
dry_eff_agy="$(cd "$TEST_ROOT" && PATH="$ISO_FULL_PATH" "$PEER_REVIEW" --dry-run --exclude agy --effort max --add-dir ./sibling-a --add-dir "$SIBLING_B" --add-dir "$SIBLING_A" "$PROMPT_FILE")"
assert_contains "peer-review --dry-run reports effort_override: max" "$dry_eff_agy" "effort_override: max"
assert_contains "peer-review --dry-run reports normalized add_dirs" "$dry_eff_agy" "add_dirs:"
assert_contains "peer-review --dry-run passes repeatable --add-dir and --effort max to claude while keeping dontAsk read-only" "$dry_eff_agy" "--add-dir ${SIBLING_A_REAL} --add-dir ${SIBLING_B_ESCAPED} -p \"\$REVIEW_PROMPT\" --model fable --effort max"
assert_contains "peer-review --dry-run passes --ephemeral and model_reasoning_effort=max to codex" "$dry_eff_agy" 'codex exec --sandbox read-only --ephemeral -m gpt-6.3-astra -c model_reasoning_effort=max -o .tmp/review-codex.md -- "$REVIEW_PROMPT"'
assert_contains "peer-review --dry-run documents why --add-dir is omitted for codex" "$dry_eff_agy" "codex --add-dir"
# Verify duplicate --add-dir ./sibling-a + $SIBLING_A was deduplicated to 1 occurrence per claude command line
claude_primary_line="$(printf '%s\n' "$dry_eff_agy" | grep '1\. \[primary\] claude' | head -n 1)"
sib_a_occurrences="$(printf '%s\n' "$claude_primary_line" | grep -o -- "--add-dir ${SIBLING_A_REAL}" | wc -l | tr -d ' ')"
if [[ "$sib_a_occurrences" -eq 1 ]]; then
  pass "peer-review deduplicates identical --add-dir paths"
else
  fail "peer-review expected 1 deduplicated --add-dir for sibling-a, got $sib_a_occurrences"
fi
codex_primary_line="$(printf '%s\n' "$dry_eff_agy" | grep '1\. \[primary\] codex' | head -n 1)"
assert_not_contains "peer-review NEVER passes --add-dir to codex exec" "$codex_primary_line" "--add-dir"

# (b) --exclude claude (peers: agy + codex) with --effort high and --add-dir
dry_eff_claude_high="$(PATH="$ISO_FULL_PATH" "$PEER_REVIEW" --dry-run --exclude claude --effort high --add-dir "$SIBLING_A" "$PROMPT_FILE")"
assert_contains "peer-review --exclude claude --effort high maps agy to gemini-4-neon-high with --add-dir" "$dry_eff_claude_high" "agy -p \"\$AGY_READONLY_PROMPT\" --sandbox --add-dir ${SIBLING_A_REAL} --model gemini-4-neon-high"
assert_not_contains "peer-review NEVER passes --effort CLI flag to agy" "$(printf '%s\n' "$dry_eff_claude_high" | grep '1\. \[primary\] agy')" "--effort"
assert_contains "peer-review --exclude claude --effort high sets codex model_reasoning_effort=high" "$dry_eff_claude_high" 'codex exec --sandbox read-only --ephemeral -m gpt-6.3-astra -c model_reasoning_effort=high'

# (c) --exclude claude with --effort max clamps agy cleanly without breaking TSV parsing
dry_eff_claude_max="$(PATH="$ISO_FULL_PATH" "$PEER_REVIEW" --dry-run --exclude claude --effort max "$PROMPT_FILE")"
assert_contains "peer-review --exclude claude --effort max keeps agy at gemini-4-neon-xhigh" "$dry_eff_claude_max" '1. [primary] agy(default):gemini-4-neon-xhigh [effort=-] -> agy -p "$AGY_READONLY_PROMPT" --sandbox --model gemini-4-neon-xhigh'
assert_contains "peer-review --exclude claude --effort max displays agy effort clamping note" "$dry_eff_claude_max" "agy encodes effort in model name"

# (d) --exclude codex (peers: agy + claude) with --effort xhigh and repeatable --add-dir
dry_eff_codex="$(PATH="$ISO_FULL_PATH" "$PEER_REVIEW" --dry-run --exclude codex --effort xhigh --add-dir "$SIBLING_A" --add-dir "$SIBLING_B" "$PROMPT_FILE")"
assert_contains "peer-review --exclude codex --effort xhigh passes both --add-dir flags to agy" "$dry_eff_codex" "agy -p \"\$AGY_READONLY_PROMPT\" --sandbox --add-dir ${SIBLING_A_REAL} --add-dir ${SIBLING_B_ESCAPED} --model gemini-4-neon-xhigh"
assert_contains "peer-review --exclude codex --effort xhigh passes both --add-dir flags and --effort xhigh to claude" "$dry_eff_codex" "--add-dir ${SIBLING_A_REAL} --add-dir ${SIBLING_B_ESCAPED} -p \"\$REVIEW_PROMPT\" --model fable --effort xhigh"

# Invalid --effort and --add-dir arguments fail fast with exit 2
for bad_pr_desc_and_args in \
  "invalid --effort value|--dry-run --exclude agy --effort bogus $PROMPT_FILE" \
  "empty --effort value|--dry-run --exclude agy --effort '' $PROMPT_FILE" \
  "missing --effort value|--exclude agy --effort" \
  "nonexistent --add-dir|--dry-run --exclude agy --add-dir $TEST_ROOT/does-not-exist $PROMPT_FILE" \
  "file passed to --add-dir|--dry-run --exclude agy --add-dir $PROMPT_FILE $PROMPT_FILE" \
  "missing --add-dir value|--exclude agy --add-dir"; do
  bad_desc="${bad_pr_desc_and_args%%|*}"
  bad_cmd="${bad_pr_desc_and_args#*|}"
  bad_rc=0
  if [[ "$bad_desc" == "empty --effort value" ]]; then
    PATH="$ISO_FULL_PATH" "$PEER_REVIEW" --dry-run --exclude agy --effort "" "$PROMPT_FILE" >/dev/null 2>&1 || bad_rc=$?
  else
    # shellcheck disable=SC2086
    PATH="$ISO_FULL_PATH" "$PEER_REVIEW" $bad_cmd >/dev/null 2>&1 || bad_rc=$?
  fi
  if [[ "$bad_rc" -eq 2 ]]; then
    pass "peer-review rejects $bad_desc (exit 2)"
  else
    fail "peer-review expected exit 2 for $bad_desc, got $bad_rc"
  fi
done

bad_empty_dir_rc=0
PATH="$ISO_FULL_PATH" "$PEER_REVIEW" --dry-run --exclude agy --add-dir "" "$PROMPT_FILE" >/dev/null 2>&1 || bad_empty_dir_rc=$?
if [[ "$bad_empty_dir_rc" -eq 2 ]]; then
  pass "peer-review rejects empty --add-dir value (exit 2)"
else
  fail "peer-review expected exit 2 for empty --add-dir value, got $bad_empty_dir_rc"
fi

# --exclude invalid harness propagates exit 2
bad_pr_rc=0
PATH="$ISO_FULL_PATH" "$PEER_REVIEW" --dry-run --exclude bogus "$PROMPT_FILE" >/dev/null 2>&1 || bad_pr_rc=$?
if [[ "$bad_pr_rc" -eq 2 ]]; then
  pass "peer-review preserves node exit 2 on invalid --exclude harness"
else
  fail "peer-review expected exit 2 on invalid --exclude, got $bad_pr_rc"
fi

# Parallel execution + TRUE STAGED BLINDNESS test!
# Claude finishes quickly (after real Fable stdout limit -> opus fallback);
# Codex sleeps 0.5s and checks that .tmp/review-claude.md DOES NOT EXIST YET while codex is running!
PR_REPO="$TEST_ROOT/pr-repo"
init_temp_repo "$PR_REPO"

(cd "$PR_REPO" && PATH="$ISO_FULL_PATH" "$PEER_REVIEW" --init >/dev/null)
if [[ -f "$PR_REPO/.tmp/.gitignore" && -z "$(git -C "$PR_REPO" status --porcelain)" ]]; then
  pass "peer-review --init creates .tmp/.gitignore and keeps git status clean before prompt rendering"
else
  fail "peer-review --init failed to exclude .tmp/"
fi

IFS=$'\t' read -r pr_bin pr_logs <<<"$(make_mock_env pr-run)"
write_mock_cli "$pr_bin/claude" "
model=\"\"
prev=\"\"
for arg in \"\$@\"; do
  if [[ \"\$prev\" == \"--model\" ]]; then model=\"\$arg\"; fi
  prev=\"\$arg\"
done
if [[ \"\$model\" == \"fable\" ]]; then
  echo \"You've hit your Fable limit · resets Dec 15, 2am (Europe/Stockholm). Switch to another model to continue.\"
  exit 1
fi
printf '### Spec Compliance\n- ✅ Spec compliant (claude %s)\n' \"\$model\"
"
write_mock_cli "$pr_bin/codex" "
out=\"\"
prev=\"\"
for arg in \"\$@\"; do
  if [[ \"\$prev\" == \"-o\" ]]; then out=\"\$arg\"; fi
  prev=\"\$arg\"
done
sleep 0.5
if [[ -e .tmp/review-claude.md ]]; then
  echo 'BLINDNESS_VIOLATION: saw .tmp/review-claude.md while running!' >&2
  exit 8
fi
printf '### Spec Compliance\n- ✅ Spec compliant (codex blind=yes)\n' >\"\$out\"
echo 'codex stderr trace' >&2
"
write_mock_cli "$pr_bin/agy" '
for arg in "$@"; do
  if [[ "$arg" == "--mode" ]]; then
    echo "FORBIDDEN --mode flag passed to agy" >&2
    exit 9
  fi
done
has_ro="no"; printf "%s" "$*" | grep -q "CRITICAL READ-ONLY CONSTRAINT" && has_ro="yes"
has_guard="no"; printf "%s" "$*" | grep -q "\[SUPERPOWERS LEAF REVIEWER\]" && has_guard="yes"
has_blind="no"; printf "%s" "$*" | grep -q "CRITICAL BLINDNESS RULE" && has_blind="yes"
printf "### Spec Compliance\n- ✅ Spec compliant (agy) readonly=%s guard=%s blind=%s subagent=%s\n" \
  "$has_ro" "$has_guard" "$has_blind" "${SUPERPOWERS_SUBAGENT:-UNSET}"
'
ISO_PR_PATH="$(build_isolated_path "$pr_bin")"

pr_out="$(cd "$PR_REPO" && PATH="$ISO_PR_PATH" "$PEER_REVIEW" --exclude agy "$PROMPT_FILE" 2>"$pr_logs/pr.err")"
assert_contains "peer-review parallel run catches real Fable stdout limit -> claude OK on opus" "$pr_out" "claude OK"
assert_contains "peer-review records opus fallback in output" "$pr_out" "model=opus"
assert_contains "peer-review codex ran truly blind (did not see review-claude.md while running)" "$pr_out" "codex  OK"
assert_contains "peer-review preserves failed Fable stdout inside .tmp/review-claude.err" "$(cat "$PR_REPO/.tmp/review-claude.err")" "You've hit your Fable limit"

if [[ -z "$(git -C "$PR_REPO" status --porcelain)" ]]; then
  pass "peer-review keeps .tmp/ completely hidden from git status / git diff"
else
  fail "peer-review polluted git status: $(git -C "$PR_REPO" status --porcelain)"
fi

# Clean between distinct test runs so codex's blindness assertion checks fresh run
(cd "$PR_REPO" && PATH="$ISO_PR_PATH" "$PEER_REVIEW" --clean >/dev/null)

# Verify agy peer gets read-only constraint, leaf-reviewer guard, blindness rule, and NO --mode plan
pr_exclude_claude="$(cd "$PR_REPO" && PATH="$ISO_PR_PATH" "$PEER_REVIEW" --exclude claude "$PROMPT_FILE" 2>"$pr_logs/pr2.err")"
assert_contains "peer-review --exclude claude succeeds for agy without --mode plan" "$pr_exclude_claude" "agy    OK"
assert_contains "peer-review prepends read-only, leaf-reviewer, and blindness guardrails for agy" "$(cat "$PR_REPO/.tmp/review-agy.md")" "readonly=yes guard=yes blind=yes subagent=1"

# Hard FAILED peer (non-quota error on stdout!) preserves stdout in .err and exits 1 even if other peer is OK
IFS=$'\t' read -r failp_bin failp_logs <<<"$(make_mock_env peer-fail)"
write_mock_cli "$failp_bin/claude" 'echo "Fatal stdout crash: bad argument"; exit 1'
cp "$pr_bin/codex" "$failp_bin/codex"
ISO_FAILP_PATH="$(build_isolated_path "$failp_bin")"
failp_rc=0
(cd "$PR_REPO" && PATH="$ISO_FAILP_PATH" "$PEER_REVIEW" --exclude agy "$PROMPT_FILE") >"$failp_logs/out" 2>"$failp_logs/err" || failp_rc=$?
if [[ "$failp_rc" -eq 1 ]]; then
  pass "peer-review exits 1 when one peer has a hard FAILED error"
else
  fail "peer-review expected exit 1 on hard peer failure, got $failp_rc"
fi
assert_contains "peer-review preserves hard-failure stdout in .tmp/review-claude.err" "$(cat "$PR_REPO/.tmp/review-claude.err")" "Fatal stdout crash: bad argument"

# Whitespace-only review on exit 0 -> FAILED (exit 1)
IFS=$'\t' read -r ws_bin ws_logs <<<"$(make_mock_env peer-ws)"
write_mock_cli "$ws_bin/claude" 'printf "   \n\t\n"; exit 0'
cp "$pr_bin/codex" "$ws_bin/codex"
ISO_WS_PATH="$(build_isolated_path "$ws_bin")"
ws_rc=0
(cd "$PR_REPO" && PATH="$ISO_WS_PATH" "$PEER_REVIEW" --exclude agy "$PROMPT_FILE") >"$ws_logs/out" 2>"$ws_logs/err" || ws_rc=$?
if [[ "$ws_rc" -eq 1 ]]; then
  pass "peer-review treats whitespace-only review output as FAILED (exit 1)"
else
  fail "peer-review expected exit 1 on whitespace-only review, got $ws_rc"
fi

# Both peers unavailable / quota-exhausted (ok_count == 0) -> exits 1
IFS=$'\t' read -r zero_bin zero_logs <<<"$(make_mock_env peer-zero)"
write_mock_cli "$zero_bin/claude" 'echo "API Error: 429 rate limit exceeded" >&2; exit 1'
ISO_ZERO_PATH="$(build_isolated_path "$zero_bin")"
zero_rc=0
(cd "$PR_REPO" && PATH="$ISO_ZERO_PATH" "$PEER_REVIEW" --exclude agy "$PROMPT_FILE") >"$zero_logs/out" 2>"$zero_logs/err" || zero_rc=$?
if [[ "$zero_rc" -eq 1 ]]; then
  pass "peer-review exits 1 when zero peers succeed (1 DEGRADED + 1 SKIPPED)"
else
  fail "peer-review expected exit 1 when ok_count==0, got $zero_rc"
fi

# Graceful degradation when 1 peer SKIPPED and 1 peer OK -> exits 0 with warning
IFS=$'\t' read -r deg_bin deg_logs <<<"$(make_mock_env degraded)"
cp "$pr_bin/claude" "$deg_bin/claude"
ISO_DEG_PATH="$(build_isolated_path "$deg_bin")"
deg_out="$(cd "$PR_REPO" && PATH="$ISO_DEG_PATH" "$PEER_REVIEW" --exclude agy "$PROMPT_FILE" 2>"$deg_logs/deg.err")"
assert_contains "peer-review gracefully skips missing codex CLI while claude succeeds" "$deg_out" "codex  SKIPPED"
assert_contains "peer-review emits degraded 2-way warning on stderr" "$(cat "$deg_logs/deg.err")" "degraded review"

# --out-dir . AND non-.tmp dirs (e.g. docs/reviews) MUST NOT create .gitignore or hide unrelated files!
ROOT_SAFE_REPO="$TEST_ROOT/root-safe-repo"
init_temp_repo "$ROOT_SAFE_REPO"
mkdir -p "$ROOT_SAFE_REPO/docs"
echo "real doc" >"$ROOT_SAFE_REPO/docs/readme.md"
(cd "$ROOT_SAFE_REPO" && PATH="$ISO_PR_PATH" "$PEER_REVIEW" --init --out-dir . >/dev/null)
(cd "$ROOT_SAFE_REPO" && PATH="$ISO_PR_PATH" "$PEER_REVIEW" --init --out-dir docs/reviews >/dev/null)
if [[ ! -e "$ROOT_SAFE_REPO/.gitignore" && ! -e "$ROOT_SAFE_REPO/docs/.gitignore" && ! -e "$ROOT_SAFE_REPO/docs/reviews/.gitignore" ]]; then
  pass "peer-review refuses to create .gitignore in repo root or non-.tmp directories"
else
  fail "peer-review dangerously created .gitignore outside .tmp/"
fi
assert_contains "non-.tmp --out-dir does NOT hide unrelated docs/readme.md from git status" "$(git -C "$ROOT_SAFE_REPO" status --porcelain -uall)" "docs/readme.md"

# Typo'd --claude-account MUST fail (NOT silently SKIP as uninstalled CLI!)
bad_acct_dry_rc=0
PATH="$ISO_PR_PATH" "$PEER_REVIEW" --dry-run --exclude agy --claude-account typo "$PROMPT_FILE" >/dev/null 2>&1 || bad_acct_dry_rc=$?
if [[ "$bad_acct_dry_rc" -ne 0 ]]; then
  pass "peer-review --dry-run rejects invalid --claude-account (non-zero, not SKIPPED)"
else
  fail "peer-review --dry-run silently skipped invalid --claude-account!"
fi

bad_acct_live_rc=0
(cd "$PR_REPO" && PATH="$ISO_PR_PATH" "$PEER_REVIEW" --exclude agy --claude-account typo "$PROMPT_FILE") >"$deg_logs/badacct.out" 2>"$deg_logs/badacct.err" || bad_acct_live_rc=$?
if [[ "$bad_acct_live_rc" -eq 1 ]]; then
  pass "peer-review live run fails (exit 1, FAILED) on invalid --claude-account instead of SKIPPED"
else
  fail "peer-review live run expected exit 1 on invalid --claude-account, got $bad_acct_live_rc"
fi
assert_contains "peer-review records FAILED (not SKIPPED) for invalid --claude-account" "$(cat "$deg_logs/badacct.out")" "claude FAILED"

# Codex stdout-only quota diagnostic triggers fallback instead of being dropped via /dev/null
IFS=$'\t' read -r cx_bin cx_logs <<<"$(make_mock_env codex-stdout)"
cp "$pr_bin/claude" "$cx_bin/claude"
write_mock_cli "$cx_bin/codex" '
model=""
out=""
prev=""
for arg in "$@"; do
  if [[ "$prev" == "-m" ]]; then model="$arg"; fi
  if [[ "$prev" == "-o" ]]; then out="$arg"; fi
  prev="$arg"
done
if [[ "$model" == "gpt-6.3-astra" ]]; then
  echo "usage_limit_reached on stdout only"
  exit 1
fi
printf "### Spec Compliance\n- ✅ Spec compliant (codex %s)\n" "$model" >"$out"
'
ISO_CX_PATH="$(build_isolated_path "$cx_bin")"
cx_out="$(cd "$PR_REPO" && PATH="$ISO_CX_PATH" "$PEER_REVIEW" --exclude agy "$PROMPT_FILE" 2>"$cx_logs/cx.err")"
assert_contains "peer-review preserves Codex stdout on failure and falls back gpt-6.3-astra -> gpt-6.2-sol" "$cx_out" "model=gpt-6.2-sol"
assert_contains "peer-review records failed Codex stdout in .tmp/review-codex.err" "$(cat "$PR_REPO/.tmp/review-codex.err")" "usage_limit_reached on stdout only"

# --clean removes review artifacts AND worker-prompt.md
touch "$PR_REPO/.tmp/worker-prompt.md"
(cd "$PR_REPO" && PATH="$ISO_PR_PATH" "$PEER_REVIEW" --clean >/dev/null)
if [[ ! -e "$PR_REPO/.tmp/review-claude.md" && ! -e "$PR_REPO/.tmp/review-codex.md" && ! -e "$PR_REPO/.tmp/review-status.tsv" && ! -e "$PR_REPO/.tmp/worker-prompt.md" ]]; then
  pass "peer-review --clean removes review artifacts and worker-prompt.md"
else
  fail "peer-review --clean left artifacts behind"
fi

# Live mocked execution verifying --effort, repeatable --add-dir (with space), and codex --ephemeral
IFS=$'\t' read -r flags_bin flags_logs <<<"$(make_mock_env peer-flags)"
write_mock_cli "$flags_bin/claude" "
effort=\"\"
perm=\"\"
dirs=()
prev=\"\"
for arg in \"\$@\"; do
  if [[ \"\$prev\" == \"--effort\" ]]; then effort=\"\$arg\"; fi
  if [[ \"\$prev\" == \"--permission-mode\" ]]; then perm=\"\$arg\"; fi
  if [[ \"\$prev\" == \"--add-dir\" ]]; then dirs+=(\"\$arg\"); fi
  prev=\"\$arg\"
done
printf 'effort=%s perm=%s dir_count=%d dir1=%s dir2=%s\n' \
  \"\$effort\" \"\$perm\" \"\${#dirs[@]}\" \"\${dirs[0]:-NONE}\" \"\${dirs[1]:-NONE}\"
"
write_mock_cli "$flags_bin/codex" "
out=\"\"
eff=\"\"
ephemeral=\"no\"
prev=\"\"
for arg in \"\$@\"; do
  if [[ \"\$arg\" == \"--ephemeral\" ]]; then ephemeral=\"yes\"; fi
  if [[ \"\$arg\" == \"--add-dir\" ]]; then
    echo 'FORBIDDEN --add-dir passed to codex in read-only review' >&2
    exit 9
  fi
  if [[ \"\$prev\" == \"-o\" ]]; then out=\"\$arg\"; fi
  if [[ \"\$prev\" == \"-c\" && \"\$arg\" == model_reasoning_effort=* ]]; then eff=\"\${arg#model_reasoning_effort=}\"; fi
  prev=\"\$arg\"
done
printf 'codex_effort=%s ephemeral=%s\n' \"\$eff\" \"\$ephemeral\" >\"\$out\"
"
write_mock_cli "$flags_bin/agy" "
model=\"\"
dirs=()
prev=\"\"
for arg in \"\$@\"; do
  if [[ \"\$arg\" == \"--effort\" ]]; then
    echo 'FORBIDDEN --effort CLI flag passed to agy' >&2
    exit 9
  fi
  if [[ \"\$prev\" == \"--model\" ]]; then model=\"\$arg\"; fi
  if [[ \"\$prev\" == \"--add-dir\" ]]; then dirs+=(\"\$arg\"); fi
  prev=\"\$arg\"
done
printf 'agy_model=%s dir_count=%d dir1=%s dir2=%s\n' \
  \"\$model\" \"\${#dirs[@]}\" \"\${dirs[0]:-NONE}\" \"\${dirs[1]:-NONE}\"
"
ISO_FLAGS_PATH="$(build_isolated_path "$flags_bin")"

flags_agy_out="$(cd "$PR_REPO" && PATH="$ISO_FLAGS_PATH" "$PEER_REVIEW" --exclude agy --effort max --add-dir "$SIBLING_A" --add-dir "$SIBLING_B" "$PROMPT_FILE" 2>"$flags_logs/agy.err")"
assert_contains "peer-review live run records effort=max for claude and codex" "$flags_agy_out" "effort=max"
assert_contains "peer-review live run passes --effort max, dontAsk, and both --add-dir paths (incl. spaces) to claude" "$(cat "$PR_REPO/.tmp/review-claude.md")" "effort=max perm=dontAsk dir_count=2 dir1=${SIBLING_A_REAL} dir2=${SIBLING_B_REAL}"
assert_contains "peer-review live run passes --ephemeral and model_reasoning_effort=max (and NO --add-dir) to codex" "$(cat "$PR_REPO/.tmp/review-codex.md")" "codex_effort=max ephemeral=yes"

flags_codex_out="$(cd "$PR_REPO" && PATH="$ISO_FLAGS_PATH" "$PEER_REVIEW" --exclude codex --effort high --add-dir "$SIBLING_A" --add-dir "$SIBLING_B" "$PROMPT_FILE" 2>"$flags_logs/codex.err")"
assert_contains "peer-review live run maps --effort high to gemini-4-neon-high for agy" "$flags_codex_out" "model=gemini-4-neon-high"
assert_contains "peer-review live run passes both --add-dir paths (incl. spaces) and mapped model to agy" "$(cat "$PR_REPO/.tmp/review-agy.md")" "agy_model=gemini-4-neon-high dir_count=2 dir1=${SIBLING_A_REAL} dir2=${SIBLING_B_REAL}"

# ---------------------------------------------------------------------------
# 6. Infinite recursion guard & skill discoverability in hooks/session-start
# ---------------------------------------------------------------------------
subagent_hook_out="$(env -i PATH="$PATH" SUPERPOWERS_SUBAGENT=1 CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$SESSION_START")"
if [[ -z "$subagent_hook_out" ]]; then
  pass "hooks/session-start exits 0 with empty output when SUPERPOWERS_SUBAGENT=1"
else
  fail "hooks/session-start leaked output when SUPERPOWERS_SUBAGENT=1: $subagent_hook_out"
fi

normal_hook_out="$(env -i PATH="$PATH" CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$SESSION_START")"
assert_contains "hooks/session-start injects peer-review.sh pointer via using-superpowers" "$normal_hook_out" "scripts/peer-review.sh"
assert_contains "hooks/session-start injects config/models.json pointer via using-superpowers" "$normal_hook_out" "config/models.json"

for skill_file in \
  "$REPO_ROOT/skills/using-superpowers/SKILL.md" \
  "$REPO_ROOT/skills/brainstorming/SKILL.md" \
  "$REPO_ROOT/skills/writing-plans/SKILL.md" \
  "$REPO_ROOT/skills/requesting-code-review/SKILL.md"; do
  skill_rel="${skill_file#"$REPO_ROOT"/}"
  skill_text="$(cat "$skill_file")"
  assert_contains "$skill_rel references scripts/peer-review.sh" "$skill_text" "scripts/peer-review.sh"
  assert_contains "$skill_rel references config/models.json" "$skill_text" "config/models.json"
  assert_contains "$skill_rel specifies running peer-review.sh by its absolute path" "$skill_text" "by its absolute path"
done

if (( FAILURES > 0 )); then
  printf 'STATUS: FAILED (%d failure(s))\n' "$FAILURES" >&2
  exit 1
fi
printf 'STATUS: PASSED\n'
