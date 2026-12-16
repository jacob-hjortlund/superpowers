# Multi-Harness Orchestration & Blind 3-Way Review

Part of superpowers:subagent-driven-development. Any of **Antigravity (`agy`)**,
**Claude Code (`claude`)**, or **OpenAI Codex (`codex`)** can act as the
orchestrator (`<self>`), dispatch implementation tasks natively or to peer
harnesses, and run symmetric blind 3-way code reviews across all three.

Never hardcode model names in prompts or skill steps. Read them from
`<plugin-root>/config/models.json`, where `<plugin-root>` is two directories
above this skill's `SKILL.md` (e.g. `~/superpowers`). Always invoke scripts in
`<plugin-root>/scripts/` **by their absolute path, from the working tree you're
executing in** — never `cd` into `<plugin-root>`.

## 1. Identify `<self>`

Determine `<self>` once at skill start from your active tool surface:

| `<self>` | Native tool surface | Native worker dispatch | Native read-only reviewer dispatch |
|----------|---------------------|------------------------|------------------------------------|
| `agy` | `invoke_subagent`, `run_command` | `invoke_subagent` (`TypeName: "self"`, `Model` from `agy.native_subagent_models.<tier>`) | `invoke_subagent` (`TypeName: "research"`, `Model` from `agy.native_subagent_models.review`) |
| `claude` | `Agent`, `Bash`, `Skill` | `Agent` (`subagent_type: "general-purpose"`, explicit `model` from the active account in `config/models.json`) | `Agent` (`subagent_type: "general-purpose"`, read-only review prompt, explicit `model` from the active account in `config/models.json`) |
| `codex` | `spawn_agent`, `followup_task`, `wait_agent` | `spawn_agent` (`fork_turns: "none"`, explicit `model` AND `reasoning_effort` from `config/models.json`) | `spawn_agent` (`fork_turns: "none"`, read-only review prompt, explicit `model` AND `reasoning_effort`) |

**Claude multi-account note:** `config/models.json` defaults `claude` to the
`cc` account (`~/.claude-5x`). If your `<self>` Claude session is running on the
`standard` account (`~/.claude`), pick models from `harnesses.claude.accounts.standard`
for native `Agent` calls and set `SUPERPOWERS_CLAUDE_ACCOUNT=standard` when
invoking scripts (or pass `--account standard` / `--claude-account standard`).

## 2. Task Routing & `[worker: ...]` Overrides

Consult `<plugin-root>/config/models.json` (or run
`node <plugin-root>/scripts/model-registry.mjs route <profile> --self <self>`)
before dispatching each implementation task:

1. **Explicit plan override (highest priority):** Check the task's heading and
   body for an optional override tag:
   - `[worker: <harness>:<tier-or-model>]` (e.g. `[worker: claude:deep]`,
     `[worker: codex:standard]`, `[worker: agy:<model-id>]`)
   - `[worker: <harness>@<account>:<tier-or-model>]` for multi-account harnesses
     (e.g. `[worker: claude@standard:standard]` to use `~/.claude` instead of
     the default `cc` account `~/.claude-5x`)
2. **Default routing (`config/models.json` → `routing`):** When no `[worker: ...]`
   tag is present, classify the task profile and look up its `harness` and `tier`:
   - `mechanical_single_file` (1–2 files, complete spec/transcription) → `fast`
   - `standard_multi_file_tdd` (multi-file TDD with clear interfaces) → `standard`
   - `complex_refactoring_architecture` (cross-cutting refactor/design) → `deep`
   - `deep_debugging_algorithms` (root-cause debugging/concurrency/algorithms) → `deep`
   - When `routing.<profile>.harness` is `"self"`, the task stays on `<self>`.
3. **Fix-loop escalation (rounds 4–5):** Bump one tier (`fast` → `standard`,
   `standard` → `deep`; if already `deep`, keep `deep` with fresh eyes or switch
   to an alternate harness).
4. **Always pass model (and effort where supported) explicitly** — never rely on
   implicit session inheritance. Standard reasoning effort across harnesses is
   `high` (or the equivalent model variant in `config/models.json`).

## 3. Dispatching the Implementer (Native vs Peer)

- **When resolved harness == `<self>` (and no alternate `@account` is requested):**
  Dispatch via `<self>`'s native subagent tool (see Section 1) using the tier's
  configured model/effort from `config/models.json`.
- **When resolved harness != `<self>` (or an explicit `@account` was requested):**
  1. Render the filled implementer prompt (`implementer-prompt.md`) to
     `<workspace>/worker-prompt.md` (already git-ignored under `.superpowers/sdd/`).
  2. Run from the working tree you're executing in:
     ```bash
     <plugin-root>/scripts/dispatch-worker.sh <harness[@account]> <tier-or-model> <workspace>/worker-prompt.md
     ```
     The script exports `SUPERPOWERS_SUBAGENT=1`, prepends the non-interactive
     leaf-worker guardrail, applies the 3-level quota/auth fallback cascade
     (same-account model downgrade → alternate account → next installed harness),
     and prints the worker's response.
  3. **Exit code `75` (`PARTIAL_WORK_ON_LIMIT`):** The worker hit a usage limit
     *after* modifying the working tree or HEAD, so `dispatch-worker.sh` refused
     a blind retry. Inspect `git status` / `git diff` and either reset or
     continue deliberately before re-dispatching.
  4. **Sandboxed commit handoff (`COMMIT_NEEDED`):** Headless workers whose
     sandbox keeps `.git` read-only (such as `codex exec --sandbox workspace-write`)
     implement, test, and leave verified changes uncommitted in the working tree
     with `COMMIT_NEEDED` in their report. When a worker reports `DONE` +
     `COMMIT_NEEDED` (or leaves `BASE == HEAD` with clean tested edits), inspect
     `git status`, `git diff`, and the report's test evidence, then stage and
     commit the task's changes on the task branch yourself **before** running
     `review-package PLAN_FILE BASE HEAD`.

## 4. Blind 3-Way Review Gate

Use this procedure for **every review gate** (per-task review, scoped fix-loop
re-review, and final whole-branch review):

1. **Initialize scratch directory & render the review prompt:**
   - Ensure `.tmp/` is git-excluded before writing any files by running
     `<plugin-root>/scripts/peer-review.sh --init` by its absolute path from the
     working tree (or pass a unique `--out-dir .tmp/<run-id>` when concurrent
     sessions share a checkout).
   - Render the active review prompt (`task-reviewer-prompt.md`,
     `re-review-prompt.md`, or `../../requesting-code-review/code-reviewer.md`,
     omitting the `Subagent (general-purpose):` wrapper header) with all
     placeholders filled to `.tmp/review-prompt.md`.
2. **Launch all three reviewers in parallel (blind):**
   - **Peer reviewers (the other two harnesses):** run by absolute path from the
     working tree:
     ```bash
     <plugin-root>/scripts/peer-review.sh --exclude <self> [--effort <level>] [--add-dir <dir> ...] .tmp/review-prompt.md
     ```
     This launches both peer harnesses in parallel in read-only mode using their
     `review` tier from `config/models.json` (with optional `--effort` override
     and repeatable read-only `--add-dir` for sibling repos), stages their
     outputs privately until both complete (preserving peer-to-peer blindness),
     and publishes `.tmp/review-<peer>.md`, `.tmp/review-<peer>.err`, and
     `.tmp/review-status.tsv`.
   - **Native self-reviewer (`<self>`):** in parallel with `peer-review.sh`,
     dispatch `<self>`'s read-only native subagent with `[SUPERPOWERS LEAF REVIEWER]`
     prepended (explicitly instructing it to bypass Superpowers workflows, never
     spawn subagents, and never read `.tmp/review-*` or `review-status.tsv`) plus
     `.tmp/review-prompt.md`. Write its returned report verbatim to
     `.tmp/review-<self>.md` only after `peer-review.sh` completes (so peers
     cannot see it while running).
3. **Blindness gate — wait for all three:** Do NOT read ANY `.tmp/review-*.md`
   file until BOTH `peer-review.sh` and `<self>`'s native review have completed.
4. **Validate collection before synthesis:**
   - Check `.tmp/review-status.tsv` and confirm `<self>`'s native review
     succeeded and is non-empty. Read **only** peer `.md` files whose status is
     `OK` (skip `SKIPPED`, `DEGRADED`, or `FAILED` peers and inspect their `.err`
     files instead).
   - If `peer-review.sh` exited non-zero (`FAILED` peer) but 1 peer is `OK` and
     `<self>` is `OK` (2 valid reviews total): inspect `.tmp/review-<peer>.err`,
     treat it as a **degraded 2-way review**, and record the failure reason in
     the ledger.
   - If **fewer than 2 valid reviews** exist (e.g. both peers failed/skipped, or
     `<self>`'s native review failed): **block advancement**, diagnose the `.err`
     output, and re-run the review gate rather than synthesizing from a single
     or zero reviews.
5. **Synthesize into one Superpowers verdict (pre-loop gate):**
   Deduplicate overlapping findings across the completed reviews and apply the
   gating rules **before** findings enter the fix loop:
   - **Critical (any model)** or **Spec Compliance ❌ (any model)** or
     **NOT ADDRESSED (any model in re-review):** blocks progress immediately —
     enters the fix loop.
   - **Important (2+ models agree):** enters the fix loop.
   - **Important (1 model only):** inspect the cited `file:line` and diff
     yourself and issue a **1-line orchestrator verification ruling** (this
     pre-loop consensus check is separate from the round-5 fix-loop cap):
     - Confirmed real → enters the fix loop.
     - Refuted / false positive → record in ledger as
       `Task <N>: Ruling: <finding> (1/3: <harness>) — <1-line technical verification> — <cost if wrong>`
       (never silently drop a finding).
   - **⚠️ Cannot verify from diff (any model):** resolve per
     [cannot-verify.md](cannot-verify.md).
   - **Minor:** record in ledger as `minor (deferred)` (never enters the fix loop).
   - **Degraded 2-way review:** note `degraded 2-way review (<peer> <status>)`
     in the ledger; Critical from either blocks, Important from both enters the
     fix loop, and single-model Important gets the 1-line verification ruling.
6. **Hygiene:** `.tmp/` is excluded via `.tmp/.gitignore` and `.git/info/exclude`.
   When finishing the branch, clean review artifacts with
   `<plugin-root>/scripts/peer-review.sh --clean` by its absolute path.
