# Shared helper library for Superpowers multi-harness scripts.
# Sourced by scripts/dispatch-worker.sh and scripts/peer-review.sh.
# shellcheck shell=bash

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

require_node() {
  command -v node >/dev/null 2>&1 || die "required tool 'node' is not on PATH"
}

byte_length() {
  local LC_ALL=C
  printf '%d' "${#1}"
}

format_attempt_label() {
  local harness="$1" account="$2" model="$3" effort="$4"
  local label="$harness"
  if [[ "$account" != "default" ]]; then
    label="${label}(${account})"
  fi
  label="${label}:${model}"
  if [[ "$effort" != "-" && -n "$effort" ]]; then
    label="${label}[effort=${effort}]"
  fi
  printf '%s' "$label"
}

# Tightened, anchored CLI/API error patterns (case-insensitive ERE).
# Avoids false positives on source code or task transcripts mentioning generic
# words like "authentication", "capacity", "quota", or bare status numbers.
SUPERPOWERS_AUTH_ERROR_PATTERN='not logged in|please log in|login expired|re-authenticate|oauth[[:space:]_-]*(token[[:space:]_-]*)?(expired|invalid|failed)|invalid api key|authentication[[:space:]_-]+(failed|error|required|expired|invalid)|unauthorized[[:space:]]+(access|request|error)|http[[:space:]]+401|api error:[[:space:]]*401|error[[:space:]]+401|\(401[[:space:]a-z]*\)'

SUPERPOWERS_LIMIT_ERROR_PATTERN='hit your .*limit|switch to another model|usage[[:space:]_-]?limit[[:space:]_-]+(reached|exceeded|hit|for)|usage_limit_reached|rate[[:space:]_-]?limit[[:space:]_-]?(reached|exceeded|hit|error)|rate_limit_exceeded|out of (usage|quota|credits)|quota[[:space:]_-]?(exceeded|exhausted|limit|reached)|resource_exhausted|http[[:space:]]+(429|529)|api error:[[:space:]]*(429|529)|error[[:space:]]+(429|529)|status[[:space:]]+(429|529)|too many requests|overloaded_error|(server|api|service)[[:space:]]+(is[[:space:]]+)?overloaded|insufficient[[:space:]_-]+(quota|capacity|credits)|at capacity|credit balance.*(low|exhausted|too low)|try again (in|at|later)|model[[:space:]]+['"'"'"`]?[a-z0-9._-]+['"'"'"`]?[[:space:]]+(is[[:space:]]+)?(unavailable|not available|not found|not supported|does not exist)|not authorized for.*model'

# Match a regex against stderr directly (no pipes -> no SIGPIPE under pipefail),
# and against stdout only when stdout is small (<= 8 KiB) or its trailing 8 KiB.
_match_diagnostic_files() {
  local pattern="$1"
  local err_file="$2"
  local out_file="$3"

  if [[ -n "$err_file" && -s "$err_file" ]]; then
    if grep -qiE "$pattern" "$err_file"; then
      return 0
    fi
  fi

  if [[ -n "$out_file" && -s "$out_file" ]]; then
    local out_bytes
    out_bytes="$(wc -c <"$out_file" | tr -d ' ')"
    if (( out_bytes <= 8192 )); then
      if grep -qiE "$pattern" "$out_file"; then
        return 0
      fi
    else
      local tail_text
      tail_text="$(tail -c 8192 "$out_file")"
      if grep -qiE "$pattern" <<<"$tail_text"; then
        return 0
      fi
    fi
  fi

  return 1
}

is_auth_error_files() {
  _match_diagnostic_files "$SUPERPOWERS_AUTH_ERROR_PATTERN" "$1" "$2"
}

is_retryable_limit_error_files() {
  _match_diagnostic_files "$SUPERPOWERS_LIMIT_ERROR_PATTERN" "$1" "$2"
}

# Safely mark the repository's `.tmp/` scratch directory (and subdirectories
# strictly under `.tmp/`) as git-ignored via `<repo>/.tmp/.gitignore` and
# anchored `/.tmp/` in `.git/info/exclude`.
# Handles both relative (`.tmp`, `.tmp/run-1`) and repo-internal absolute paths
# (`$PWD/.tmp/...`), while refusing to write `.gitignore` or exclusions into
# repo root or arbitrary non-`.tmp` directories (such as `src/` or `docs/`).
ensure_tmp_excluded() {
  local dir="$1"
  [[ -n "$dir" ]] || return 0

  if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    case "${dir#./}" in
      .tmp|.tmp/*)
        mkdir -p "$dir"
        if [[ ! -e "$dir/.gitignore" ]]; then
          (set -C; printf '*\n' >"$dir/.gitignore") 2>/dev/null || true
        fi
        ;;
    esac
    return 0
  fi

  local toplevel abs_top abs_dir rel_path
  toplevel="$(git rev-parse --show-toplevel 2>/dev/null || true)"
  [[ -n "$toplevel" ]] || return 0
  abs_top="$(cd "$toplevel" 2>/dev/null && pwd -P || true)"
  [[ -n "$abs_top" ]] || return 0

  # Resolve candidate path relative to repo root without creating arbitrary dirs first.
  local candidate_abs=""
  if [[ "$dir" == /* ]]; then
    candidate_abs="$dir"
  else
    candidate_abs="$PWD/$dir"
  fi

  # Normalize lexical `.` / `..` via Node so non-existent `.tmp/...` subdirs resolve accurately.
  abs_dir="$(node -e 'const path=require("node:path"); process.stdout.write(path.resolve(process.argv[1]));' "$candidate_abs" 2>/dev/null || true)"
  [[ -n "$abs_dir" ]] || return 0

  # Only auto-manage `<repo>/.tmp` or `<repo>/.tmp/...` (never repo root or `src/`/`docs/`).
  if [[ "$abs_dir" != "$abs_top/.tmp" && "$abs_dir" != "$abs_top/.tmp/"* ]]; then
    return 0
  fi

  mkdir -p "$abs_dir"
  local tmp_root="$abs_top/.tmp"
  if [[ ! -e "$tmp_root/.gitignore" ]]; then
    (set -C; printf '*\n' >"$tmp_root/.gitignore") 2>/dev/null || true
  fi

  local exclude_file
  exclude_file="$(git rev-parse --git-path info/exclude 2>/dev/null || true)"
  if [[ -n "$exclude_file" ]]; then
    mkdir -p "$(dirname "$exclude_file")" 2>/dev/null || true
    touch "$exclude_file" 2>/dev/null || true
    if ! grep -qxF '/.tmp/' "$exclude_file" 2>/dev/null && ! grep -qxF '.tmp/' "$exclude_file" 2>/dev/null; then
      if [[ -s "$exclude_file" ]] && [[ -n "$(tail -c 1 "$exclude_file")" ]]; then
        printf '\n' >>"$exclude_file" 2>/dev/null || true
      fi
      printf '/.tmp/\n' >>"$exclude_file" 2>/dev/null || true
    fi
  fi
}

# Execute claude CLI with strict OAuth credential isolation so account switching
# (cc vs standard) is never silently hijacked by inherited API-key/token env vars.
# Set SUPERPOWERS_ALLOW_CLAUDE_ENV_AUTH=1 to opt back into env-var auth.
run_claude_cli() {
  local cli="$1"
  local claude_cfg="$2"
  shift 2

  local env_args=()
  if [[ "${SUPERPOWERS_ALLOW_CLAUDE_ENV_AUTH:-0}" != "1" ]]; then
    env_args+=(-u ANTHROPIC_API_KEY -u ANTHROPIC_AUTH_TOKEN -u CLAUDE_CODE_OAUTH_TOKEN)
  fi
  if [[ "$claude_cfg" != "-" && -n "$claude_cfg" ]]; then
    env_args+=("CLAUDE_CONFIG_DIR=$claude_cfg")
  else
    env_args+=(-u CLAUDE_CONFIG_DIR)
  fi

  env "${env_args[@]}" "$cli" "$@"
}

describe_claude_env_prefix() {
  local claude_cfg="$1"
  local prefix="env"
  if [[ "${SUPERPOWERS_ALLOW_CLAUDE_ENV_AUTH:-0}" != "1" ]]; then
    prefix="${prefix} -u ANTHROPIC_API_KEY -u ANTHROPIC_AUTH_TOKEN -u CLAUDE_CODE_OAUTH_TOKEN"
  fi
  if [[ "$claude_cfg" != "-" && -n "$claude_cfg" ]]; then
    prefix="${prefix} CLAUDE_CONFIG_DIR=${claude_cfg}"
  else
    prefix="${prefix} -u CLAUDE_CONFIG_DIR"
  fi
  printf '%s' "$prefix"
}
