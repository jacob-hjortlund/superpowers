---
name: requesting-code-review
description: Use when completing tasks, implementing major features, or before merging to verify work meets requirements
---

# Requesting Code Review

Dispatch a code reviewer subagent to catch issues before they cascade. The reviewer gets precisely crafted context for evaluation — never your session's history.

**Core principle:** Review early, review often.

## When to Request Review

**Mandatory:**
- After completing major feature
- Before merge to main

**Optional but valuable:**
- When stuck (fresh perspective)
- Before refactoring (baseline check)
- After fixing complex bug

**Executing a plan?** superpowers:subagent-driven-development reviews each task with its own task reviewer, and both it and superpowers:executing-plans end with one whole-branch review using [code-reviewer.md](code-reviewer.md). Follow their review steps; don't add a review of your own after each task.

## How to Request (Blind 3-Way Review)

Every review runs blindly across all three harnesses (**Antigravity `agy`**, **Claude Code `claude`**, and **OpenAI Codex `codex`**) using the `review` models in `<plugin-root>/config/models.json` (`<plugin-root>` is `../../` from this `SKILL.md`). Never hardcode model names.

**1. Identify `<self>` and get git SHAs:**
Determine `<self>` from your active harness (`agy` = `invoke_subagent`/`run_command`, `claude` = `Agent`/`Bash`/`Skill`, `codex` = `spawn_agent`/`wait_agent`), and resolve the git range:
```bash
BASE_SHA=$(git rev-parse HEAD~1)  # or: git merge-base origin/main HEAD
HEAD_SHA=$(git rev-parse HEAD)
```

**2. Initialize `.tmp/` and render the active review prompt to `.tmp/review-prompt.md`:**

Run `<plugin-root>/scripts/peer-review.sh --init` by its absolute path from the working tree so `.tmp/` is git-excluded before writing any files. Fill the prompt body from [code-reviewer.md](code-reviewer.md) (omitting its `Subagent (general-purpose):` wrapper header) and write it to `.tmp/review-prompt.md`:

**Placeholders:**
- `[DESCRIPTION]` - Brief summary of what you built
- `[PLAN_OR_REQUIREMENTS]` - What it should do
- `[BASE_SHA]` - Starting commit
- `[HEAD_SHA]` - Ending commit

**3. Launch all three reviewers in parallel (blind):**

Run these **simultaneously** from the working tree you're executing in:
- **Peer reviewers (the other two harnesses):** run `<plugin-root>/scripts/peer-review.sh --exclude <self> .tmp/review-prompt.md` by its absolute path (the same flow applies to design-spec, builder-check, and plan reviews, not only git diffs; pass `--effort <level>` to override review effort and repeatable `--add-dir <dir>` to grant read-only access to sibling repos). It runs both peer harnesses in parallel in read-only mode (with automatic same-harness model/account fallback on quota limits), stages outputs privately until both finish, and publishes `.tmp/review-<peer>.md`, `.tmp/review-<peer>.err`, and `.tmp/review-status.tsv`.
- **Native self-reviewer (`<self>`):** dispatch `<self>`'s native read-only subagent (`invoke_subagent` with `TypeName: "research"` on `agy`, `Agent` on `claude`, `spawn_agent {fork_turns: "none"}` on `codex`) using the `review` tier from `<plugin-root>/config/models.json` (for `claude` on `~/.claude`, use `accounts.standard`), prepending `[SUPERPOWERS LEAF REVIEWER]` (bypass Superpowers skills, never spawn subagents, never read `.tmp/review-*` or `review-status.tsv`) to `.tmp/review-prompt.md`. Write its returned review verbatim to `.tmp/review-<self>.md` only after `peer-review.sh` completes.

**4. Wait until all three complete and verify collection:**

Do NOT read ANY `.tmp/review-*.md` file until both `peer-review.sh` and `<self>`'s native review have finished. Then check `.tmp/review-status.tsv` and confirm `<self>`'s review succeeded:
- Read **only** peer `.md` files whose status is `OK` (inspect `.err` for any `SKIPPED`, `DEGRADED`, or `FAILED` peer).
- If `peer-review.sh` exited non-zero but 1 peer is `OK` and `<self>` is `OK`, note a degraded 2-way review with the `.err` cause.
- If fewer than 2 valid reviews completed, **do not proceed** — diagnose `.err` and re-run the review gate.

**5. Synthesize into one Superpowers verdict & act on feedback:**

Deduplicate findings across the completed reviews and apply the gate:
- **Critical (any model):** blocks progress — fix immediately.
- **Important (2+ models agree):** enters the fix loop — fix before proceeding.
- **Important (1 model only):** inspect the cited `file:line` and diff directly and give a **1-line orchestrator verification ruling** (confirm → fix; refute → state concrete technical evidence; never silently drop).
- **Minor:** note for later.
- Push back if a reviewer is wrong (with technical reasoning).

When done, clean temporary review artifacts with `<plugin-root>/scripts/peer-review.sh --clean` by its absolute path (or leave `.tmp/` git-excluded).

## Common Rationalizations

| Excuse | Reality |
|--------|---------|
| "I'll just review the diff myself instead of dispatching a reviewer" | You're the coordinator — reviewing the diff inline burns the context window you need to keep driving the work. Dispatch a reviewer subagent: the diff and the evaluation live in its context, and only the findings come back to you. |
| "The reviewer needs my whole session history to understand the change" | Hand it precisely crafted context, never your session's history. That keeps the reviewer on the work product, not your thought process. |

## Red Flags

**Never:**
- Skip review because "it's simple"
- Ignore Critical issues
- Proceed with unfixed Important issues
- Argue with valid technical feedback

**If reviewer wrong:**
- Push back with technical reasoning
- Show code/tests that prove it works
- Request clarification

See template at: [code-reviewer.md](code-reviewer.md)
