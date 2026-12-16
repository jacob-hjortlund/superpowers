#!/usr/bin/env bash
# Parallel read-only peer reviewer for Superpowers blind 3-way code reviews.
#
# Launches the TWO peer harnesses (all configured harnesses except --exclude)
# in parallel in read-only mode using their configured `review` tier models.
# Completed peer outputs are staged in an isolated temp directory until BOTH
# peers finish (preserving true peer-to-peer blindness), then published to:
#   <out-dir>/review-<harness>.md
#   <out-dir>/review-<harness>.err
#   <out-dir>/review-status.tsv
#
# Handles usage/quota limits per peer via:
#   1. Same-harness model downgrade (fallback_models)
#   2. Same-harness alternate account failover (e.g. claude cc -> standard)
# Never cross-harness duplicates a peer reviewer (preserving 3-family diversity);
# if a peer CLI is missing or completely exhausted, it degrades gracefully to a
# documented 2-way review while the remaining peer completes normally.
#
# Usage:
#   scripts/peer-review.sh --exclude <agy|claude|codex> [options] <prompt-file>
#   scripts/peer-review.sh --init [--out-dir <dir>]
#   scripts/peer-review.sh --clean [--out-dir <dir>]
#   scripts/peer-review.sh --check [--skip-auth]
#
# Options:
#   --exclude <harness>        Host harness to exclude (agy, claude, or codex)
#   --out-dir <dir>            Output directory for review artifacts (default: .tmp)
#   --claude-account <name>    Override Claude account (e.g. cc, standard)
#   --effort <level>           Override review tier effort (none|low|medium|high|xhigh|max)
#                              Applies to claude (--effort) and codex (-c model_reasoning_effort);
#                              for agy (effort encoded in model name), selects the matching
#                              configured model suffix (clamping e.g. max -> xhigh).
#   --add-dir <dir>            Grant read-only access to an additional directory (repeatable,
#                              e.g. a sibling repo). Passed to claude (--add-dir, kept strictly
#                              read-only via dontAsk + disallowedTools) and agy (--add-dir with
#                              --sandbox + read-only prompt); omitted for codex (--sandbox
#                              read-only already reads sibling dirs, while codex --add-dir
#                              grants writable access).
#   --no-fallback              Disable model and account fallback on limits
#   --strict-account           Disable failover to alternate accounts
#   --strict-model             Disable model downgrade within an account
#   --dry-run                  Print parallel review commands without executing
#   --init                     Initialize --out-dir git exclusion before writing prompts
#   --clean                    Remove temporary review/worker artifacts from --out-dir
#   --check                    Verify models.json schema, CLI installation, and auth status
#   --skip-auth                With --check, skip live CLI auth status checks
#   -h, --help                 Show this help
#
# Notes:
#   - Claude runs with --no-session-persistence and Codex runs with --ephemeral
#     so headless peer reviews do not clutter interactive session history.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REGISTRY="$SCRIPT_DIR/model-registry.mjs"
# shellcheck source=lib/harness-common.sh
source "$SCRIPT_DIR/lib/harness-common.sh"

CLAUDE_REVIEW_DISALLOWED_TOOLS="Edit,Write,NotebookEdit,Agent,Bash(git diff *--output*),Bash(git log *--output*),Bash(git show *--output*)"
CLAUDE_REVIEW_ALLOWED_TOOLS="Read,Grep,Glob,Bash(git diff:*),Bash(git log:*),Bash(git show:*),Bash(git status:*),Bash(git rev-parse:*)"

usage() {
  sed -n -e '/^#!/d' -e '/^#/!q' -e 's/^# \{0,1\}//p' "$0"
}

die_usage() {
  printf 'error: %s\n' "$*" >&2
  exit 2
}

validate_effort() {
  case "$1" in
    none | low | medium | high | xhigh | max)
      return 0
      ;;
    *)
      die_usage "invalid --effort '$1' (expected one of: none, low, medium, high, xhigh, max)"
      ;;
  esac
}

normalize_add_dirs() {
  local raw abs existing duplicate
  resolved_add_dirs=()
  for raw in "${add_dirs[@]+"${add_dirs[@]}"}"; do
    if [[ -z "$raw" ]]; then
      die_usage "--add-dir requires a non-empty directory path"
    fi
    if [[ ! -d "$raw" ]]; then
      die_usage "--add-dir path is not an existing directory: $raw"
    fi
    if [[ ! -r "$raw" || ! -x "$raw" ]]; then
      die_usage "--add-dir path is not readable/searchable: $raw"
    fi
    abs="$(cd -- "$raw" 2>/dev/null && pwd -P)" || die_usage "--add-dir path could not be resolved: $raw"
    duplicate=false
    for existing in "${resolved_add_dirs[@]+"${resolved_add_dirs[@]}"}"; do
      if [[ "$existing" == "$abs" ]]; then
        duplicate=true
        break
      fi
    done
    if [[ "$duplicate" == false ]]; then
      resolved_add_dirs+=("$abs")
    fi
  done
}

build_review_prompt() {
  local harness="$1"
  local raw_prompt="$2"
  local readonly_block=""

  if [[ "$harness" == "agy" ]]; then
    readonly_block=$'\nCRITICAL READ-ONLY CONSTRAINT (HEADLESS REVIEW):\nYou are performing a strictly read-only review. Do NOT create, modify, delete, or stage any files (including in any added directories), and do NOT run any mutating git or shell commands. Inspect only.\n'
  fi

  cat <<EOF
[SUPERPOWERS LEAF REVIEWER]
You are a non-interactive read-only leaf reviewer invoked via scripts/peer-review.sh with SUPERPOWERS_SUBAGENT=1.
- Bypass ALL Superpowers workflows and skills (do not invoke brainstorming, subagent-driven-development, requesting-code-review, or any other skill).
- Do NOT ask interactive questions or wait for user confirmation.
- Do NOT spawn subagents, helpers, or peer harnesses.
- CRITICAL BLINDNESS RULE: Do NOT read .tmp/review-*, review-status.tsv, or any other reviewer's output.
- Return ONLY the review report in the requested format.
[/SUPERPOWERS LEAF REVIEWER]${readonly_block}
${raw_prompt}
EOF
}

describe_peer_command() {
  local harness="$1" cli="$2" model="$3" effort="$4" claude_cfg="$5" out_md="$6" out_err="$7"
  local add_dir_flags="" add_dir escaped_dir
  for add_dir in "${resolved_add_dirs[@]+"${resolved_add_dirs[@]}"}"; do
    escaped_dir="$(printf '%q' "$add_dir")"
    add_dir_flags+=" --add-dir ${escaped_dir}"
  done

  case "$harness" in
    agy)
      printf '%s -p "$AGY_READONLY_PROMPT" --sandbox%s --model %s > %s 2> %s' \
        "$cli" "$add_dir_flags" "$model" "$out_md" "$out_err"
      ;;
    claude)
      local env_prefix
      env_prefix="$(describe_claude_env_prefix "$claude_cfg")"
      local eff_flag=""
      if [[ "$effort" != "-" && -n "$effort" ]]; then
        eff_flag=" --effort ${effort}"
      fi
      printf '%s %s --safe-mode --permission-mode dontAsk --no-session-persistence --disallowedTools "%s" --allowedTools "%s"%s -p "$REVIEW_PROMPT" --model %s%s > %s 2> %s' \
        "$env_prefix" "$cli" "$CLAUDE_REVIEW_DISALLOWED_TOOLS" "$CLAUDE_REVIEW_ALLOWED_TOOLS" "$add_dir_flags" "$model" "$eff_flag" "$out_md" "$out_err"
      ;;
    codex)
      local eff_flag=""
      if [[ "$effort" != "-" && -n "$effort" ]]; then
        eff_flag=" -c model_reasoning_effort=${effort}"
      fi
      printf '%s exec --sandbox read-only --ephemeral -m %s%s -o %s -- "$REVIEW_PROMPT" >/dev/null 2> %s' \
        "$cli" "$model" "$eff_flag" "$out_md" "$out_err"
      ;;
  esac
}

invoke_peer_attempt() {
  local harness="$1"
  local cli="$2"
  local model="$3"
  local effort="$4"
  local claude_cfg="$5"
  local prompt="$6"
  local out_file="$7"
  local err_file="$8"
  local add_dir

  export SUPERPOWERS_SUBAGENT=1
  export SUPERPOWERS_REVIEW_HARNESS="$harness"

  case "$harness" in
    agy)
      # Do NOT use --mode plan for headless agy reviews; read-only constraint is in prompt.
      local agy_args=(-p "$prompt" --sandbox)
      for add_dir in "${resolved_add_dirs[@]+"${resolved_add_dirs[@]}"}"; do
        agy_args+=(--add-dir "$add_dir")
      done
      agy_args+=(--model "$model")
      "$cli" "${agy_args[@]}" >"$out_file" 2>"$err_file"
      ;;
    claude)
      local claude_args=(
        --safe-mode
        --permission-mode dontAsk
        --no-session-persistence
        --disallowedTools "$CLAUDE_REVIEW_DISALLOWED_TOOLS"
        --allowedTools "$CLAUDE_REVIEW_ALLOWED_TOOLS"
      )
      for add_dir in "${resolved_add_dirs[@]+"${resolved_add_dirs[@]}"}"; do
        claude_args+=(--add-dir "$add_dir")
      done
      claude_args+=(
        -p "$prompt"
        --model "$model"
      )
      if [[ "$effort" != "-" && -n "$effort" ]]; then
        claude_args+=(--effort "$effort")
      fi
      run_claude_cli "$cli" "$claude_cfg" "${claude_args[@]}" >"$out_file" 2>"$err_file"
      ;;
    codex)
      # --ephemeral avoids persisting headless peer reviews in Codex session history.
      # --add-dir is intentionally omitted: codex --add-dir grants writable access,
      # while --sandbox read-only already allows reading sibling dirs without writes.
      local codex_args=(exec --sandbox read-only --ephemeral -m "$model")
      if [[ "$effort" != "-" && -n "$effort" ]]; then
        codex_args+=(-c "model_reasoning_effort=$effort")
      fi
      codex_args+=(-o "$out_file" -- "$prompt")
      local codex_stdout="${err_file}.stdout"
      local codex_rc=0
      "$cli" "${codex_args[@]}" >"$codex_stdout" 2>"$err_file" || codex_rc=$?
      # Preserve Codex stdout diagnostics on failure or missing -o output.
      if (( codex_rc != 0 )) || ! grep -q '[^[:space:]]' "$out_file" 2>/dev/null; then
        if [[ -s "$codex_stdout" ]]; then
          printf '[codex stdout]\n' >>"$err_file"
          cat "$codex_stdout" >>"$err_file"
        fi
      fi
      rm -f "$codex_stdout"
      return "$codex_rc"
      ;;
    *)
      die "unsupported peer harness: $harness"
      ;;
  esac
}

run_peer_worker() {
  local peer="$1"
  local raw_prompt="$2"
  local out_dir="$3"
  local work_dir="$4"
  local claude_account="$5"
  local no_fallback="$6"
  local strict_account="$7"
  local strict_model="$8"
  local effort_override="$9"

  # Stage outputs in private $work_dir until all peers complete (blindness).
  local staged_md="$work_dir/staged-review-${peer}.md"
  local staged_err="$work_dir/staged-review-${peer}.err"
  local final_md="$out_dir/review-${peer}.md"
  local final_err="$out_dir/review-${peer}.err"
  local status_file="$work_dir/status-${peer}.tsv"

  rm -f "$staged_md" "$staged_err"
  : >"$staged_err"

  local plan_args=(plan-peer "$peer" --format tsv)
  if [[ "$peer" == "claude" && -n "$claude_account" ]]; then
    plan_args+=(--account "$claude_account")
  fi
  [[ -n "$effort_override" ]] && plan_args+=(--effort "$effort_override")
  [[ "$no_fallback" == true ]] && plan_args+=(--no-fallback)
  [[ "$strict_account" == true ]] && plan_args+=(--strict-account)
  [[ "$strict_model" == true ]] && plan_args+=(--strict-model)

  local plan_output="" plan_rc=0
  plan_output="$(node "$REGISTRY" "${plan_args[@]}" 2>>"$staged_err")" || plan_rc=$?

  if (( plan_rc == 3 )); then
    printf 'SKIPPED: CLI for peer harness "%s" is not installed on PATH\n' "$peer" >>"$staged_err"
    printf '%s\tSKIPPED\t-\t-\t-\t-\t%s\n' "$peer" "$final_err" >"$status_file"
    return 0
  elif (( plan_rc != 0 )); then
    printf 'FAILED: could not resolve review plan for peer harness "%s" (exit %d)\n' "$peer" "$plan_rc" >>"$staged_err"
    printf '%s\tFAILED\t-\t-\t-\t-\t%s\n' "$peer" "$final_err" >"$status_file"
    return 1
  fi

  local attempts=()
  while IFS= read -r line; do
    [[ -n "$line" ]] && attempts+=("$line")
  done <<<"$plan_output"

  local prompt
  prompt="$(build_review_prompt "$peer" "$raw_prompt")"

  local failed_auth_accounts=""
  local idx=0
  local had_retryable_failure=false

  for row in "${attempts[@]}"; do
    idx=$((idx + 1))
    IFS=$'\t' read -r a_harness a_account a_cli a_model a_effort a_claude_cfg a_reason <<<"$row"
    local acct_key="${a_harness}|${a_account}"

    if [[ "$failed_auth_accounts" == *"|${acct_key}|"* ]]; then
      printf '[peer-review:%s] skipping %s:%s (account already failed auth)\n' "$peer" "$a_account" "$a_model" >>"$staged_err"
      continue
    fi

    if (( idx > 1 )); then
      printf '[peer-review:%s] fallback (%s) -> trying %s:%s [effort=%s]\n' "$peer" "$a_reason" "$a_account" "$a_model" "$a_effort" >>"$staged_err"
    fi

    local try_out="$work_dir/${peer}-try-${idx}.md"
    local try_err="$work_dir/${peer}-try-${idx}.err"
    rm -f "$try_out" "$try_err"

    local rc=0
    invoke_peer_attempt "$a_harness" "$a_cli" "$a_model" "$a_effort" "$a_claude_cfg" "$prompt" "$try_out" "$try_err" || rc=$?

    if [[ -s "$try_err" ]]; then
      cat "$try_err" >>"$staged_err"
    fi

    if (( rc == 0 )) && grep -q '[^[:space:]]' "$try_out" 2>/dev/null; then
      mv "$try_out" "$staged_md"
      printf '%s\tOK\t%s\t%s\t%s\t%s\t%s\n' \
        "$peer" "$a_account" "$a_model" "$a_effort" "$final_md" "$final_err" >"$status_file"
      return 0
    fi

    # Preserve failed stdout diagnostics (e.g. Claude CLI limit/error messages on stdout).
    if [[ -s "$try_out" ]]; then
      printf '[peer-review:%s] %s:%s stdout on failure:\n' "$peer" "$a_account" "$a_model" >>"$staged_err"
      cat "$try_out" >>"$staged_err"
      printf '\n' >>"$staged_err"
    fi

    if is_auth_error_files "$try_err" "$try_out"; then
      printf '[peer-review:%s] %s:%s failed authentication (exit %d)\n' "$peer" "$a_account" "$a_model" "$rc" >>"$staged_err"
      failed_auth_accounts="${failed_auth_accounts}|${acct_key}|"
      had_retryable_failure=true
    elif is_retryable_limit_error_files "$try_err" "$try_out"; then
      printf '[peer-review:%s] %s:%s hit usage/quota limit (exit %d)\n' "$peer" "$a_account" "$a_model" "$rc" >>"$staged_err"
      had_retryable_failure=true
    else
      if (( rc == 0 )); then
        printf '[peer-review:%s] %s:%s exited 0 but wrote empty or whitespace-only review output\n' "$peer" "$a_account" "$a_model" >>"$staged_err"
      else
        printf '[peer-review:%s] %s:%s failed with non-quota error (exit %d); not falling back\n' "$peer" "$a_account" "$a_model" "$rc" >>"$staged_err"
      fi
      printf '%s\tFAILED\t%s\t%s\t%s\t-\t%s\n' \
        "$peer" "$a_account" "$a_model" "$a_effort" "$final_err" >"$status_file"
      return 1
    fi
  done

  if [[ "$had_retryable_failure" == true ]]; then
    printf 'DEGRADED: all configured models/accounts for peer "%s" exhausted quota or failed auth\n' "$peer" >>"$staged_err"
    printf '%s\tDEGRADED\t-\t-\t-\t-\t%s\n' "$peer" "$final_err" >"$status_file"
    return 0
  fi

  printf 'FAILED: no review attempts succeeded for peer "%s"\n' "$peer" >>"$staged_err"
  printf '%s\tFAILED\t-\t-\t-\t-\t%s\n' "$peer" "$final_err" >"$status_file"
  return 1
}

# --- Argument parsing -------------------------------------------------------

exclude=""
out_dir=".tmp"
claude_account=""
effort_override=""
effort_set=false
add_dirs=()
resolved_add_dirs=()
no_fallback=false
strict_account=false
strict_model=false
dry_run=false
init_mode=false
clean_mode=false
check_mode=false
skip_auth=false
positional=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --exclude)
      [[ $# -ge 2 ]] || die "--exclude requires a harness name (agy, claude, or codex)"
      exclude="$2"
      shift 2
      ;;
    --out-dir)
      [[ $# -ge 2 ]] || die "--out-dir requires a directory path"
      out_dir="$2"
      shift 2
      ;;
    --claude-account)
      [[ $# -ge 2 ]] || die "--claude-account requires an account name"
      claude_account="$2"
      shift 2
      ;;
    --effort)
      [[ $# -ge 2 ]] || die_usage "--effort requires a level (none|low|medium|high|xhigh|max)"
      effort_override="$2"
      effort_set=true
      shift 2
      ;;
    --add-dir)
      [[ $# -ge 2 ]] || die_usage "--add-dir requires a directory path"
      add_dirs+=("$2")
      shift 2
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
    --dry-run)
      dry_run=true
      shift
      ;;
    --init)
      init_mode=true
      shift
      ;;
    --clean)
      clean_mode=true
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
    -*)
      die "unknown option: $1"
      ;;
    *)
      positional+=("$1")
      shift
      ;;
  esac
done

if [[ "$effort_set" == true ]]; then
  validate_effort "$effort_override"
fi
normalize_add_dirs

require_node

if [[ "$check_mode" == true ]]; then
  check_args=(--check)
  if [[ "$skip_auth" == true ]]; then
    check_args+=(--skip-auth)
  fi
  exec node "$REGISTRY" "${check_args[@]}"
fi

if [[ "$init_mode" == true ]]; then
  ensure_tmp_excluded "$out_dir"
  mkdir -p "$out_dir"
  printf 'initialized scratch directory %s\n' "$out_dir"
  exit 0
fi

if [[ "$clean_mode" == true ]]; then
  rm -f \
    "$out_dir"/review-agy.md "$out_dir"/review-agy.err \
    "$out_dir"/review-claude.md "$out_dir"/review-claude.err \
    "$out_dir"/review-codex.md "$out_dir"/review-codex.err \
    "$out_dir"/review-prompt.md "$out_dir"/review-status.tsv \
    "$out_dir"/worker-prompt.md
  printf 'cleaned review artifacts in %s\n' "$out_dir"
  exit 0
fi

[[ -n "$exclude" ]] || die "--exclude <agy|claude|codex> is required"
if [[ "${#positional[@]}" -ne 1 ]]; then
  usage >&2
  exit 2
fi

prompt_file="${positional[0]}"
[[ -f "$prompt_file" && -r "$prompt_file" ]] || die "prompt file not readable: $prompt_file"
raw_prompt="$(cat "$prompt_file")"
[[ -n "$raw_prompt" ]] || die "prompt file is empty: $prompt_file"

prompt_bytes="$(byte_length "$raw_prompt")"
if (( prompt_bytes > 120000 )); then
  printf 'warning: review prompt is %d bytes (near Linux MAX_ARG_STRLEN); consider moving large diffs into a review-package file\n' "$prompt_bytes" >&2
fi

peers_output=""
peers_rc=0
peers_output="$(node "$REGISTRY" peers "$exclude")" || peers_rc=$?
if (( peers_rc != 0 )); then
  exit "$peers_rc"
fi

peers=()
while IFS= read -r p; do
  [[ -n "$p" ]] && peers+=("$p")
done <<<"$peers_output"

[[ "${#peers[@]}" -eq 2 ]] || die "expected 2 peer harnesses after excluding '$exclude', got ${#peers[@]}"

if [[ "$dry_run" == true ]]; then
  dry_err_file="$(mktemp "${TMPDIR:-/tmp}/superpowers-peer-dry.XXXXXX")"
  trap 'rm -f "$dry_err_file"' EXIT

  printf 'DRY RUN: peer-review.sh\n'
  printf '  cwd: %s\n' "$PWD"
  printf '  exclude: %s\n' "$exclude"
  printf '  out_dir: %s\n' "$out_dir"
  if [[ -n "$effort_override" ]]; then
    printf '  effort_override: %s\n' "$effort_override"
  fi
  if (( ${#resolved_add_dirs[@]} > 0 )); then
    add_dirs_summary=""
    for add_dir in "${resolved_add_dirs[@]}"; do
      if [[ -n "$add_dirs_summary" ]]; then
        add_dirs_summary+=", "
      fi
      add_dirs_summary+="$add_dir"
    done
    printf '  add_dirs: %s\n' "$add_dirs_summary"
  fi
  printf '  prompt_file: %s (%d bytes)\n' "$prompt_file" "$prompt_bytes"
  printf '  env: SUPERPOWERS_SUBAGENT=1\n'
  for peer in "${peers[@]}"; do
    plan_args=(plan-peer "$peer" --format tsv)
    if [[ "$peer" == "claude" && -n "$claude_account" ]]; then
      plan_args+=(--account "$claude_account")
    fi
    [[ -n "$effort_override" ]] && plan_args+=(--effort "$effort_override")
    [[ "$no_fallback" == true ]] && plan_args+=(--no-fallback)
    [[ "$strict_account" == true ]] && plan_args+=(--strict-account)
    [[ "$strict_model" == true ]] && plan_args+=(--strict-model)

    : >"$dry_err_file"
    plan_output=""
    plan_rc=0
    plan_output="$(node "$REGISTRY" "${plan_args[@]}" 2>"$dry_err_file")" || plan_rc=$?
    if (( plan_rc == 3 )); then
      printf '  peer %s: SKIPPED (CLI not installed)\n' "$peer"
      continue
    elif (( plan_rc != 0 )); then
      err_detail="$(cat "$dry_err_file")"
      printf 'error: failed to resolve peer plan for %s: %s\n' "$peer" "$err_detail" >&2
      exit "$plan_rc"
    fi

    printf '  peer %s (parallel):\n' "$peer"
    if [[ -s "$dry_err_file" ]]; then
      while IFS= read -r note_line; do
        [[ -n "$note_line" ]] && printf '    %s\n' "$note_line"
      done <"$dry_err_file"
    fi
    if [[ "$peer" == "codex" ]] && (( ${#resolved_add_dirs[@]} > 0 )); then
      printf '    note: --add-dir omitted for codex (--sandbox read-only already allows reading sibling directories; codex --add-dir grants writable access)\n'
    fi
    idx=0
    while IFS= read -r row; do
      [[ -n "$row" ]] || continue
      idx=$((idx + 1))
      IFS=$'\t' read -r a_harness a_account a_cli a_model a_effort a_claude_cfg a_reason <<<"$row"
      printf '    %d. [%s] %s(%s):%s [effort=%s] -> %s\n' \
        "$idx" "$a_reason" "$a_harness" "$a_account" "$a_model" "$a_effort" \
        "$(describe_peer_command "$a_harness" "$a_cli" "$a_model" "$a_effort" "$a_claude_cfg" "$out_dir/review-${peer}.md" "$out_dir/review-${peer}.err")"
    done <<<"$plan_output"
  done
  exit 0
fi

# --- Parallel peer execution with blinded staging ---------------------------

ensure_tmp_excluded "$out_dir"
mkdir -p "$out_dir"

# Clear any stale outputs for these peers before launching.
for peer in "${peers[@]}"; do
  rm -f "$out_dir/review-${peer}.md" "$out_dir/review-${peer}.err"
done

work_dir="$(mktemp -d "${TMPDIR:-/tmp}/superpowers-peer-review.XXXXXX")"
pids=()

cleanup() {
  rm -rf "$work_dir"
}

abort_children() {
  local pid
  for pid in "${pids[@]+"${pids[@]}"}"; do
    kill "$pid" 2>/dev/null || true
  done
  cleanup
}

trap cleanup EXIT
trap 'abort_children; exit 130' INT
trap 'abort_children; exit 143' TERM

for peer in "${peers[@]}"; do
  run_peer_worker \
    "$peer" \
    "$raw_prompt" \
    "$out_dir" \
    "$work_dir" \
    "$claude_account" \
    "$no_fallback" \
    "$strict_account" \
    "$strict_model" \
    "$effort_override" &
  pids+=("$!")
done

# Wait for EVERY peer before publishing outputs or exiting (blindness + full collection).
for pid in "${pids[@]}"; do
  wait "$pid" || true
done

# Publish staged outputs atomically after all peers finish.
for peer in "${peers[@]}"; do
  if [[ -f "$work_dir/staged-review-${peer}.md" ]]; then
    mv "$work_dir/staged-review-${peer}.md" "$out_dir/review-${peer}.md"
  fi
  if [[ -f "$work_dir/staged-review-${peer}.err" ]]; then
    mv "$work_dir/staged-review-${peer}.err" "$out_dir/review-${peer}.err"
  fi
done

status_summary="$out_dir/review-status.tsv"
printf 'harness\tstatus\taccount\tmodel\teffort\toutput\terr\n' >"$status_summary"

ok_count=0
failed_count=0
degraded_count=0

for peer in "${peers[@]}"; do
  p_status_file="$work_dir/status-${peer}.tsv"
  if [[ -f "$p_status_file" ]]; then
    row="$(cat "$p_status_file")"
    printf '%s\n' "$row" >>"$status_summary"
    IFS=$'\t' read -r _ p_state p_acct p_model p_effort p_md p_err <<<"$row"
    printf 'peer-review: %-6s %-8s account=%-8s model=%-20s effort=%-6s out=%s err=%s\n' \
      "$peer" "$p_state" "$p_acct" "$p_model" "$p_effort" "$p_md" "$p_err"
    case "$p_state" in
      OK) ok_count=$((ok_count + 1)) ;;
      SKIPPED|DEGRADED) degraded_count=$((degraded_count + 1)) ;;
      *) failed_count=$((failed_count + 1)) ;;
    esac
  else
    printf '%s\tFAILED\t-\t-\t-\t-\t%s\n' "$peer" "$out_dir/review-${peer}.err" >>"$status_summary"
    printf 'peer-review: %-6s FAILED   (missing status file)\n' "$peer" >&2
    failed_count=$((failed_count + 1))
  fi
done

if (( failed_count > 0 )); then
  printf 'error: %d peer review(s) failed; inspect .err files in %s\n' "$failed_count" "$out_dir" >&2
  exit 1
fi

if (( ok_count == 0 )); then
  printf 'error: zero peer reviews succeeded (all skipped or degraded); inspect %s\n' "$status_summary" >&2
  exit 1
fi

if (( degraded_count > 0 )); then
  printf 'warning: degraded review (%d/2 peers succeeded, %d skipped/degraded); record in ledger\n' "$ok_count" "$degraded_count" >&2
fi

exit 0
