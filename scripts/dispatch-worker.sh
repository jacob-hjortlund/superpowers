#!/usr/bin/env bash
# Host-agnostic headless worker dispatcher for Superpowers multi-harness orchestration.
#
# Resolves <harness> and <tier-or-model> from config/models.json, exports
# SUPERPOWERS_SUBAGENT=1, prepends the non-interactive leaf-worker guardrail,
# and executes the target harness headlessly in the current working directory.
#
# Automatically handles usage/quota limits via a 3-level fallback cascade:
#   1. Same-harness, same-account model downgrade (fallback_models)
#   2. Same-harness alternate account failover (e.g. claude cc -> standard)
#   3. Cross-harness failover at the same capability tier (fallback_order)
# Refuses blind retries (exit 75) if a failed attempt modified the git working
# tree (including further edits to already-dirty files, untracked file contents,
# or HEAD).
#
# Usage:
#   scripts/dispatch-worker.sh [options] <harness[@account]> <tier-or-model> <prompt-file>
#   scripts/dispatch-worker.sh --check [--skip-auth]
#
# Options:
#   --account <name>   Override account for multi-account harnesses (e.g. cc, standard)
#   --dry-run          Print resolved command plan without executing any CLI
#   --no-fallback      Disable all model, account, and cross-harness fallback
#   --strict-account   Disable failover to alternate accounts on the same harness
#   --strict-model     Disable model downgrade within an account
#   --check            Verify models.json schema, CLI installation, and auth status
#   --skip-auth        With --check, skip live CLI auth status checks
#   -h, --help         Show this help

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REGISTRY="$SCRIPT_DIR/model-registry.mjs"
# shellcheck source=lib/harness-common.sh
source "$SCRIPT_DIR/lib/harness-common.sh"

usage() {
  sed -n -e '/^#!/d' -e '/^#/!q' -e 's/^# \{0,1\}//p' "$0"
}

# Content-aware fingerprint of HEAD, staged & unstaged diffs, and all
# non-ignored untracked file contents. Fails closed (non-zero) on git errors.
git_tree_fingerprint() {
  if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    printf 'NO_GIT'
    return 0
  fi

  node -e '
    const crypto = require("node:crypto");
    const fs = require("node:fs");
    const path = require("node:path");
    const { spawnSync } = require("node:child_process");

    function runGit(args, allowFail = false) {
      const res = spawnSync("git", args, { maxBuffer: 64 * 1024 * 1024 });
      if (res.error) throw res.error;
      if (res.status !== 0 && !allowFail) {
        throw new Error(`git ${args.join(" ")} failed with status ${res.status}`);
      }
      return res;
    }

    const toplevel = runGit(["rev-parse", "--show-toplevel"]).stdout.toString("utf8").trim();
    const hash = crypto.createHash("sha256");
    const headRes = runGit(["-C", toplevel, "rev-parse", "HEAD"], true);
    hash.update("HEAD\0");
    hash.update(headRes.status === 0 ? headRes.stdout : "NO_HEAD");
    hash.update("\0STATUS\0");
    hash.update(runGit(["-C", toplevel, "status", "--porcelain=v1", "-uall", "-z"]).stdout);
    hash.update("\0DIFF\0");
    hash.update(runGit(["-C", toplevel, "diff", "--binary"]).stdout);
    hash.update("\0CACHED\0");
    hash.update(runGit(["-C", toplevel, "diff", "--cached", "--binary"]).stdout);
    hash.update("\0UNTRACKED\0");

    const untrackedRaw = runGit(["-C", toplevel, "ls-files", "-o", "--exclude-standard", "-z"]).stdout;
    const files = untrackedRaw.toString("utf8").split("\0").filter(Boolean).sort();
    for (const rel of files) {
      const fullPath = path.join(toplevel, rel);
      hash.update(rel);
      hash.update("\0");
      try {
        const st = fs.lstatSync(fullPath);
        if (st.isSymbolicLink()) {
          hash.update("L\0");
          hash.update(fs.readlinkSync(fullPath));
        } else if (st.isFile()) {
          hash.update("F\0");
          hash.update(fs.readFileSync(fullPath));
        } else {
          hash.update(`O:${st.mode}\0`);
        }
      } catch (err) {
        hash.update(`ERR:${err.code || err.message}\0`);
      }
      hash.update("\0");
    }

    process.stdout.write(hash.digest("hex"));
  '
}

build_guardrail_prompt() {
  local raw_prompt="$1"
  cat <<EOF
[SUPERPOWERS LEAF WORKER]
You are a non-interactive leaf worker invoked via scripts/dispatch-worker.sh with SUPERPOWERS_SUBAGENT=1.
- Bypass ALL Superpowers workflows and skills (do not invoke brainstorming, subagent-driven-development, requesting-code-review, or any other skill).
- Do NOT ask interactive questions or wait for user confirmation.
- Do NOT spawn subagents, helpers, or peer harnesses.
- Execute the prompt below directly in the current working directory and report back per its requested format.
- If your sandbox keeps .git read-only and blocks git commit (for example codex --sandbox workspace-write), leave your verified changes clean in the working tree and include COMMIT_NEEDED in your final status report so the orchestrator commits them.
[/SUPERPOWERS LEAF WORKER]

${raw_prompt}
EOF
}

run_harness_attempt() {
  local harness="$1"
  local cli="$2"
  local model="$3"
  local effort="$4"
  local claude_cfg="$5"
  local prompt="$6"
  local out_file="$7"
  local err_file="$8"

  export SUPERPOWERS_SUBAGENT=1
  export SUPERPOWERS_WORKER_HARNESS="$harness"

  case "$harness" in
    agy)
      "$cli" -p "$prompt" --sandbox --model "$model" >"$out_file" 2>"$err_file"
      ;;
    claude)
      local claude_args=(-p "$prompt" --model "$model" --dangerously-skip-permissions --disable-slash-commands --no-session-persistence)
      if [[ "$effort" != "-" && -n "$effort" ]]; then
        claude_args+=(--effort "$effort")
      fi
      run_claude_cli "$cli" "$claude_cfg" "${claude_args[@]}" >"$out_file" 2>"$err_file"
      ;;
    codex)
      local codex_args=(exec --sandbox workspace-write -m "$model")
      if [[ "$effort" != "-" && -n "$effort" ]]; then
        codex_args+=(-c "model_reasoning_effort=$effort")
      fi
      codex_args+=(-- "$prompt")
      "$cli" "${codex_args[@]}" >"$out_file" 2>"$err_file"
      ;;
    *)
      die "unsupported harness: $harness"
      ;;
  esac
}

describe_command() {
  local harness="$1" cli="$2" model="$3" effort="$4" claude_cfg="$5"
  case "$harness" in
    agy)
      printf '%s -p "$FULL_PROMPT" --sandbox --model %s' "$cli" "$model"
      ;;
    claude)
      local env_prefix
      env_prefix="$(describe_claude_env_prefix "$claude_cfg")"
      local eff_flag=""
      if [[ "$effort" != "-" && -n "$effort" ]]; then
        eff_flag=" --effort ${effort}"
      fi
      printf '%s %s -p "$FULL_PROMPT" --model %s%s --dangerously-skip-permissions --disable-slash-commands --no-session-persistence' \
        "$env_prefix" "$cli" "$model" "$eff_flag"
      ;;
    codex)
      local eff_flag=""
      if [[ "$effort" != "-" && -n "$effort" ]]; then
        eff_flag=" -c model_reasoning_effort=${effort}"
      fi
      printf '%s exec --sandbox workspace-write -m %s%s -- "$FULL_PROMPT"' "$cli" "$model" "$eff_flag"
      ;;
  esac
}

# --- Argument parsing -------------------------------------------------------

account=""
dry_run=false
no_fallback=false
strict_account=false
strict_model=false
check_mode=false
skip_auth=false
positional=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --account)
      [[ $# -ge 2 ]] || die "--account requires a value"
      account="$2"
      shift 2
      ;;
    --dry-run)
      dry_run=true
      shift
      ;;
    --no-fallback)
      no_fallback=true
      shift
      ;;
    --strict-account)
      strict_account=true
      shift
      ;;
    --strict-model)
      strict_model=true
      shift
      ;;
    --check)
      check_mode=true
      shift
      ;;
    --skip-auth)
      skip_auth=true
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    --)
      shift
      positional+=("$@")
      break
      ;;
    -)
      positional+=("$1")
      shift
      ;;
    -*)
      die "unknown option: $1"
      ;;
    *)
      positional+=("$1")
      shift
      ;;
  esac
done

require_node

if [[ "$check_mode" == true ]]; then
  check_args=(--check)
  if [[ "$skip_auth" == true ]]; then
    check_args+=(--skip-auth)
  fi
  exec node "$REGISTRY" "${check_args[@]}"
fi

if [[ "${#positional[@]}" -ne 3 ]]; then
  usage >&2
  exit 2
fi

target_harness="${positional[0]}"
tier_or_model="${positional[1]}"
prompt_file="${positional[2]}"

if [[ "$prompt_file" == "-" ]]; then
  raw_prompt="$(cat)"
else
  [[ -f "$prompt_file" && -r "$prompt_file" ]] || die "prompt file not readable: $prompt_file"
  raw_prompt="$(cat "$prompt_file")"
fi

[[ -n "$raw_prompt" ]] || die "prompt file is empty: $prompt_file"

plan_args=(plan-worker "$target_harness" "$tier_or_model" --format tsv)
[[ -n "$account" ]] && plan_args+=(--account "$account")
[[ "$no_fallback" == true ]] && plan_args+=(--no-fallback)
[[ "$strict_account" == true ]] && plan_args+=(--strict-account)
[[ "$strict_model" == true ]] && plan_args+=(--strict-model)

plan_output=""
plan_rc=0
plan_output="$(node "$REGISTRY" "${plan_args[@]}")" || plan_rc=$?
if (( plan_rc != 0 )); then
  exit "$plan_rc"
fi

attempt_lines=()
while IFS= read -r line; do
  [[ -n "$line" ]] && attempt_lines+=("$line")
done <<<"$plan_output"

[[ "${#attempt_lines[@]}" -gt 0 ]] || die "no dispatch attempts available for $target_harness:$tier_or_model"

full_prompt="$(build_guardrail_prompt "$raw_prompt")"
prompt_bytes="$(byte_length "$full_prompt")"
if (( prompt_bytes > 120000 )); then
  printf 'warning: rendered worker prompt is %d bytes (near Linux MAX_ARG_STRLEN); consider moving large context into brief files\n' "$prompt_bytes" >&2
fi

if [[ "$dry_run" == true ]]; then
  printf 'DRY RUN: dispatch-worker.sh\n'
  printf '  cwd: %s\n' "$PWD"
  printf '  env: SUPERPOWERS_SUBAGENT=1\n'
  printf '  prompt_file: %s (%d bytes with leaf-worker guardrail)\n' "$prompt_file" "$prompt_bytes"
  printf '  attempt_plan (%d candidate(s)):\n' "${#attempt_lines[@]}"
  idx=0
  for row in "${attempt_lines[@]}"; do
    idx=$((idx + 1))
    IFS=$'\t' read -r a_harness a_account a_cli a_model a_effort a_claude_cfg a_reason <<<"$row"
    printf '    %d. [%s] %s -> %s\n' \
      "$idx" \
      "$a_reason" \
      "$(format_attempt_label "$a_harness" "$a_account" "$a_model" "$a_effort")" \
      "$(describe_command "$a_harness" "$a_cli" "$a_model" "$a_effort" "$a_claude_cfg")"
  done
  exit 0
fi

# Ensure `.tmp/` scratch directory (relative or repo-internal absolute) is
# excluded from git before launching any worker that might run `git add -A`.
if [[ "$prompt_file" != "-" ]]; then
  ensure_tmp_excluded "$(dirname "$prompt_file")"
fi

# --- Live execution with 3-level fallback & content-aware dirty-tree guard --

work_dir="$(mktemp -d "${TMPDIR:-/tmp}/superpowers-dispatch.XXXXXX")"
cleanup() {
  rm -rf "$work_dir"
}
trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

before_fp="$(git_tree_fingerprint)" || die "failed to fingerprint git working tree before dispatch"
failed_auth_accounts=""
last_rc=1
last_err_file=""
last_out_file=""
attempt_idx=0
total_attempts="${#attempt_lines[@]}"

for row in "${attempt_lines[@]}"; do
  attempt_idx=$((attempt_idx + 1))
  IFS=$'\t' read -r a_harness a_account a_cli a_model a_effort a_claude_cfg a_reason <<<"$row"
  acct_key="${a_harness}|${a_account}"
  label="$(format_attempt_label "$a_harness" "$a_account" "$a_model" "$a_effort")"

  if [[ "$failed_auth_accounts" == *"|${acct_key}|"* ]]; then
    printf '[dispatch-worker] skipping %s (account %s/%s already failed auth)\n' "$label" "$a_harness" "$a_account" >&2
    continue
  fi

  if (( attempt_idx > 1 )); then
    printf '[dispatch-worker] fallback (%s) -> trying %s\n' "$a_reason" "$label" >&2
  fi

  out_file="$work_dir/attempt-${attempt_idx}.out"
  err_file="$work_dir/attempt-${attempt_idx}.err"
  last_out_file="$out_file"
  last_err_file="$err_file"

  rc=0
  run_harness_attempt "$a_harness" "$a_cli" "$a_model" "$a_effort" "$a_claude_cfg" "$full_prompt" "$out_file" "$err_file" || rc=$?
  last_rc="$rc"

  if (( rc == 0 )); then
    if grep -q '[^[:space:]]' "$out_file" 2>/dev/null; then
      printf '[dispatch-worker] completed via %s (%s)\n' "$label" "$a_reason" >&2
      if [[ -s "$err_file" ]]; then
        cat "$err_file" >&2
      fi
      cat "$out_file"
      exit 0
    fi
    printf '[dispatch-worker] %s exited 0 with empty stdout; treating as failure\n' "$label" >&2
    rc=1
    last_rc=1
  fi

  if is_auth_error_files "$err_file" "$out_file"; then
    printf '[dispatch-worker] %s failed authentication (exit %d)\n' "$label" "$rc" >&2
    failed_auth_accounts="${failed_auth_accounts}|${acct_key}|"
  elif is_retryable_limit_error_files "$err_file" "$out_file"; then
    printf '[dispatch-worker] %s hit usage/quota limit (exit %d)\n' "$label" "$rc" >&2
  else
    printf '[dispatch-worker] %s failed with non-quota error (exit %d); not falling back\n' "$label" "$rc" >&2
    if [[ -s "$err_file" ]]; then
      cat "$err_file" >&2
    fi
    if [[ -s "$out_file" ]]; then
      cat "$out_file" >&2
    fi
    exit "$rc"
  fi

  # Always verify the working tree was NOT mutated before retrying or reporting
  # a clean exhaustion (including final and --no-fallback attempts).
  after_fp=""
  if ! after_fp="$(git_tree_fingerprint)"; then
    printf 'error: %s hit a limit and post-attempt git fingerprinting failed; refusing blind retry (exit 75).\n' "$label" >&2
    exit 75
  fi
  if [[ "$after_fp" != "$before_fp" ]]; then
    printf 'error: %s hit a limit after modifying the working tree or HEAD; refusing blind retry (exit 75). Inspect git status/diff before continuing or resetting.\n' "$label" >&2
    if [[ -s "$err_file" ]]; then
      cat "$err_file" >&2
    fi
    if [[ -s "$out_file" ]]; then
      cat "$out_file" >&2
    fi
    exit 75
  fi
done

printf 'error: all %d dispatch attempt(s) exhausted for %s:%s\n' "$total_attempts" "$target_harness" "$tier_or_model" >&2
if [[ -n "$last_err_file" && -s "$last_err_file" ]]; then
  cat "$last_err_file" >&2
fi
if [[ -n "$last_out_file" && -s "$last_out_file" ]]; then
  cat "$last_out_file" >&2
fi
exit "${last_rc:-1}"
