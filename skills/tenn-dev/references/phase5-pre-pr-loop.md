# Phase 5: Hybrid Pre-PR Review Loop & Inter-Loop Drift Check

## Contents
1. [Preflight & Engine Selection](#1-preflight--engine-selection)
2. [Engine A: CodeRabbit CLI (Primary)](#2-engine-a-coderabbit-cli-primary)
3. [Engine B: Native Cross-Model Adversarial Gate (Fallback)](#3-engine-b-native-cross-model-adversarial-gate-fallback)
4. [Finding Triage, Resolution & Simplicity Filter](#4-finding-triage-resolution--simplicity-filter)
5. [Phase 5b: Inter-Loop Drift & Intent Check](#5-phase-5b-inter-loop-drift--intent-check)
6. [Loop Caps, Stagnation Detection & Exit Criteria](#6-loop-caps-stagnation-detection--exit-criteria)

---

## 1. Preflight & Engine Selection

Before running the first review pass, inspect the target repository and available review tools deterministically from the target repository root:

```bash
bash <skill-dir>/scripts/preflight_phase5.sh --repo "$(git rev-parse --show-toplevel)"
```

Always pass `--repo` explicitly so the target repository root is inspected reliably even if the shell CWD is a subdirectory or the skill directory (pass `--help` if you need flag details). Exit codes: `0` = valid JSON on stdout; `1` = precondition error (missing dir, non-git repo, `--base` ref not found or no common ancestor); `2` = CLI usage error (unknown flag, missing/empty value, or dash-prefixed `--base`).

The script outputs a JSON summary covering:
- `git`: `is_repo`, `repo_root`, `current_branch`, `base_branch`, counts (`committed_files_count`, `staged_files_count`, `unstaged_files_count`, `untracked_files_count`), and `has_changes`
- `coderabbit`: `available`, `path`, `version`, `authenticated`, and `status` (from `coderabbit auth status --agent`)
- `local_scanners`: installed local security/lint tools on `PATH` (`gitleaks`, `semgrep`, `bandit`, `ruff`, `eslint`, `tsc`, `golangci-lint`, `shellcheck`)
- `recommendation`: `engine` (`"coderabbit"` or `"native_adversarial"`) and shell-quoted `command`

### Engine Decision Tree
1. If `git.base_branch` is empty, re-run preflight with an explicit `--base <branch>`. If `git.has_changes` is `false`, stop and verify why there is no diff against `git.base_branch` before running any reviewer. (Note: if local `<base_branch>` is stale relative to `origin/<base_branch>`, diffs can appear inflated — note it rather than silently altering git refs.)
2. If `recommendation.engine == "coderabbit"` (i.e., `coderabbit.available == true` **and** `coderabbit.authenticated == true`, and user did not request native-only):
   - Use **Engine A (CodeRabbit CLI)** as the primary Phase 5a gate.
3. Otherwise (CodeRabbit missing, signed out, unreachable in a sandbox, or rate-limited without credit consent):
   - Announce the fallback reason briefly and use **Engine B (Native Cross-Model Adversarial Gate)**.

---

## 2. Engine A: CodeRabbit CLI (Primary)

### Running a Review Pass
Run `recommendation.command` from the preflight JSON directly inside the target repository root (it already shell-quotes the resolved base ref, including `origin/<base>` when no local base branch exists, and adds `--include-untracked` when needed). Manual equivalent:

```bash
# Default: committed + staged + tracked unstaged changes vs base branch
coderabbit review --agent --gate major --base <base_branch>

# If preflight reported git.untracked_files_count > 0 (new files not yet git-added):
coderabbit review --agent --gate major --base <base_branch> --include-untracked
```

Operational rules:
- **Allow generous time:** CodeRabbit reviews frequently take **5–20+ minutes** depending on diff size. Run the command in the background (or with an extended timeout) and wait at least 15 minutes before treating it as stuck.
- **Parse NDJSON + exit code:** `--agent` emits one JSON object per line to `stdout`.
  - Exit code `0` with completed review and `0` critical/major findings → **Pass 5a is CLEAR**.
  - Exit code `2` → Findings at or above `--gate major` were reported. Extract every finding's `file`, `line`, `severity`, `description`, and `suggestion`.
  - Other non-zero exit codes (e.g., exit `1` / crash / network error) → **Never treat as CLEAR.** Capture the error and fall back to **Engine B** (noting the fallback in the final report).
- **Guard against `review_skipped`:** If the completion event has `status: "review_skipped"`, no review actually ran (typically because new files are untracked or the base branch mismatch hid changes). **Never treat `review_skipped` as clean.** Fix the scope (`--include-untracked` or `--base <branch>`) and re-run.
- **Never spend paid credits silently:** If output returns `status: "awaiting_confirmation"` (usage-based review offer), **do not** automatically rerun with `--use-credits`. Ask the user in chat whether to authorize `--use-credits` for this pass or fall back to **Engine B (Native Adversarial Gate)**.
- **Rate limits:** If CodeRabbit reports an hourly/daily rate limit, do not retry in a tight loop. Switch to **Engine B** for the remainder of Phase 5 (or pause if the user prefers waiting for reset) and note the switch in the final report.
- **Optional `--deep`:** Only pass `--deep` if the user explicitly requests GitHub-PR-parity deep mode and accepts the extra runtime.

---

## 3. Engine B: Native Cross-Model Adversarial Gate (Fallback)

When CodeRabbit CLI is unavailable, unauthenticated, or rate-limited, run a **fresh-context, cross-model adversarial gate** paired with deterministic local checks:

1. **Run available local scanners** (optional, read-only): Run any project-relevant tools reported in preflight `local_scanners` (`gitleaks`, `semgrep`, `bandit`, `ruff`, `eslint`, `tsc`, `golangci-lint`, `shellcheck`) plus repo-specific analyzers (such as `go vet` or `cargo clippy`) on changed files and capture any warnings.
2. **Spawn a fresh adversarial reviewer for pass `<k>`:**
   - Resolve `<base_ref>` to the local base branch (or `origin/<base_branch>` if local ref is absent).
   - On Antigravity: call `swarm(action="add", name="pre-pr-gate-<k>", workspace="inherit", model=<opposite-top-tier>)` — **never pass `fork`** so the reviewer sees the diff cold without author rationalizations. Always include the pass number `-<k>` (e.g. `pre-pr-gate-1`, `pre-pr-gate-2`) since Antigravity does not allow reusing killed names. On other harnesses, follow [vendor-adapters.md](vendor-adapters.md).
   - Model pin (per [reviewer-roster.md](reviewer-roster.md)):
     - If `impl_author_family` is Gemini → **Claude Top-Tier**
     - If `impl_author_family` is Claude → **Gemini Top-Tier**
3. **Adversarial Gate Brief Template:**

```markdown
You are `@pre-pr-gate-<k>`, an independent pre-PR code reviewer seeing this branch cold.
Inspect the full cumulative branch diff (`git status`, `git diff "$(git merge-base <base_ref> HEAD)"` — if no merge-base exists, inspect `git diff HEAD` and note the scope warning — plus untracked files from `git ls-files --others --exclude-standard`) and read surrounding call sites directly.

Mandate — hunt exclusively for real merge-blocking defects:
1. Correctness & logic bugs (off-by-one, null/empty handling, state desync, broken error paths, race conditions).
2. Security & data safety (injection, auth/authz bypass, secret exposure, unsafe deserialization, SSRF/XSS/path traversal).
3. Resource & performance hazards (leaks, unbounded loops/memory, N+1 queries, blocking hot paths).
4. Regression & contract breaks (broken public APIs, schema/migration mismatches, weakened or mocked-out test assertions, silent error swallowing).
5. Missing tests for critical or failure paths introduced by this diff.

Rules:
- Ignore cosmetic style nits unless they hide a real defect.
- Cite exact `file:line`, concrete failure scenario, and severity (`Critical`, `Major`, `Minor/Nit`) for every finding.
- Output `VERDICT: CLEAR` if there are 0 Critical and 0 Major issues, else `VERDICT: BLOCKED`.
- Tag `@coordinator` when done on Antigravity.

Base ref: <base_ref>
Untracked files: <list or "none">
Deterministic check & scanner output: <summary>
```

4. Wait via `swarm_wait`, record the findings, and call `swarm(action="kill", name="pre-pr-gate-<k>")` so the next loop pass spawns an unpolluted fresh reviewer.

---

## 4. Finding Triage, Resolution & Simplicity Filter

For every finding returned by Engine A or Engine B:

| Severity | Action |
| :--- | :--- |
| **Critical** | Must fix — unless provably a false positive (document exact code proof if waiving). |
| **Major** | Must fix — unless it is a false positive OR introduces brittle/disproportionate complexity (in which case solve the underlying risk more simply or document the waiver explicitly). |
| **Minor / Nit** | Fix only if trivial (<5 lines, zero structural churn, clearly improves readability). Otherwise defer/ignore to avoid noise and regression risk. |

After applying any code fixes (including trivial Minor fixes):
1. Re-run all deterministic **Verification Commands** from the Intent Contract.
2. Fix any test/typecheck/lint breakage before moving to Phase 5b.

---

## 5. Phase 5b: Inter-Loop Drift & Intent Check

**Mandatory after every fix pass:** After resolving findings from pass `k` with code edits and confirming deterministic checks pass, run a Drift & Intent Check **before** starting pass `k+1` (or before closing out at the loop cap).

Why this step exists: iterative review-fix loops frequently cause **intent drift** — fixing one reviewer warning by widening scope, adding fragile special cases, relaxing validation/tests, or mutating core behavior away from what the user actually asked for.

### Model Assignment for Phase 5b
- **`@drift-checker-<k>` (required after every fix pass):** Fresh context (no `fork`), `workspace: "inherit"`, pinned to **Seat A's cross-family Top-Tier model** per [reviewer-roster.md](reviewer-roster.md) (or fresh subagent / peer CLI per [vendor-adapters.md](vendor-adapters.md)).
- **`@simplicity-veto-<k>` (add when pass `k` fixes touched >3 files or added new abstractions/branches):** Fresh context, `workspace: "inherit"`, pinned to **Seat B's opposite Top-Tier model** per [reviewer-roster.md](reviewer-roster.md) specifically to veto over-engineered fixes.

### Drift Check Brief Template
```markdown
You are `@drift-checker-<k>` running the Phase 5b Inter-Loop Drift & Intent Audit after fix pass <k>.
Compare the cumulative branch diff (`git diff "$(git merge-base <base_ref> HEAD)"` plus untracked files from `git ls-files --others --exclude-standard`) and the latest pass-<k> fixes against the locked Intent Contract below.

Audit questions:
1. Core Goal Preservation: Does the implementation still deliver the exact Core Goal cleanly?
2. Non-Goal & Scope Discipline: Did pass-<k> fixes creep into Non-Goals or modify unrelated code?
3. Invariant & Test Integrity: Are all Core Invariants and Acceptance Criteria genuinely upheld? Flag any weakened test assertions, bypassed checks, silent error swallowing, or hacky workarounds.
4. Complexity & Brittleness: Did fixing review comments make the code convoluted or fragile where a cleaner fix exists?

Output (tag `@coordinator` when done on Antigravity):
- `DRIFT_STATUS: CLEAN` or `DRIFT_STATUS: DRIFT_DETECTED`
- If `DRIFT_DETECTED`: cite exact `file:line`, what drifted from the Intent Contract, and whether to revert or refactor before the next review pass.

[Paste locked Intent Contract and <base_ref>]
[Paste brief list of pass-<k> findings resolved and files touched]
```

### Handling Drift Results
- `DRIFT_STATUS: CLEAN` → Kill Phase 5b worker(s) and proceed to pass `k+1` (or exit if pass `k` hit the loop cap — see §6).
- `DRIFT_STATUS: DRIFT_DETECTED` → Kill Phase 5b worker(s), revert or cleanly refactor the drifted change, re-run deterministic Verification Commands, log the drift correction for the final report, and then proceed to pass `k+1`.

---

## 6. Loop Caps, Stagnation Detection & Exit Criteria

Maintain a compact per-pass ledger in your working state:
- `Pass k`: Engine used, Critical/Major count, findings fixed/waived, Phase 5b drift verdict.

### Pass Lifecycle & Exit Rules
After running Phase 5a on pass `k`:
1. **Clean exit (0 edits needed):** If Phase 5a was not `review_skipped`, deterministic checks pass, and **0 unresolved Critical/Major** findings remain (either 0 reported, or all explicitly waived with code proof and **0 code edits** applied on pass `k`), exit cleanly. Skip an extra 5b run if no code changed since the prior clean 5b check (or since Phase 4 on pass 1); log any waivers in the Final Delivery Report.
2. **Fixes applied (`k < max_passes`):** Whenever any code edits are applied (including trivial Minor fixes), re-run Verification Commands → run mandatory Phase 5b Drift Check (reverting/refactoring and re-verifying if drift is detected) → advance to pass `k+1` to verify the fixes clear Phase 5a.
3. **Loop cap reached (`k == max_passes`):** Default cap is **3 passes** (configurable by the user up to a hard cap of **5**). If fixes were applied on the final pass, still run Verification Commands and Phase 5b on the final diff, then stop and report that final-pass fixes were drift-checked but not re-scanned by a subsequent 5a pass (along with any remaining open findings).

### Stop Early & Escalate to the User When
- **Stagnation / Oscillation:** Two consecutive passes flag the exact same finding already addressed/waived, or fixes oscillate (fixing issue X re-introduces issue Y). Stop immediately and ask the user to break the tie rather than burning additional passes.
- **Repeated Drift:** Two consecutive passes trigger `DRIFT_DETECTED` on the same area — stop and reconcile the conflicting requirements with the user.
