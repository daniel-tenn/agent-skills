---
name: tenn-dev
description: >-
  Runs a five-phase swarm development workflow: plan, cross-model four-reviewer
  plan review, implementation, cross-model implementation review, and an
  iterative pre-PR code-review loop (CodeRabbit CLI primary with fresh-context
  adversarial fallback) guarded by inter-loop intent and drift checks. Use when
  implementing non-trivial features, refactors, or multi-file changes where
  pinned cross-family reviews (Claude + Gemini), simplicity/YAGNI pushback, and
  pre-PR quality gates matter, or when the user invokes /tenn-dev. Don't use
  for quick single-file edits, typo fixes, pure Q&A, or read-only research.
compatibility: >-
  Optimized for Google Antigravity's swarm tool with per-worker model pinning;
  includes portable fallback adapters for Claude Code, Codex CLI, and Gemini
  CLI. Optional: CodeRabbit CLI for Phase 5 primary reviews.
license: MIT
metadata:
  author: daniel-tenn
  version: "1.0.0"
---

# tenn-dev — Cross-Model Swarm Development Workflow

A five-phase development workflow built around **cross-model diversity** (always pairing Claude and Gemini), **explicit simplicity pushback**, and an **iterative pre-PR quality gate** that checks for intent drift between every fix cycle.

On Google Antigravity, this skill explicitly instructs you to use the `swarm` tool (`models`, `title`, `add`, `status`, `model`, `kill`) to run review panels, parallel implementation waves, and adversarial/drift gates. On other agent harnesses (Claude Code, Codex CLI, Gemini CLI), read [references/vendor-adapters.md](references/vendor-adapters.md) before starting Phase 2 to map each step to native subagents or external CLIs.

## Workflow Progress

Track progress through all five phases:

- [ ] **Phase 1:** Explore codebase, draft implementation plan, and write the **Intent Contract**
- [ ] **Phase 2:** Run 4-reviewer cross-model swarm review on the plan, synthesize revisions, lock the Intent Contract, and pause for user sign-off (unless autonomous mode was requested)
- [ ] **Phase 3:** Implement the approved plan and verify with local tests, typecheck, and linters
- [ ] **Phase 4:** Run fresh 4-reviewer cross-model swarm review on the implementation diff and apply accepted revisions
- [ ] **Phase 5:** Run hybrid pre-PR review loop (5a Review → Resolve → 5b Drift & Intent Check) until clear or loop cap is reached

---

## Core Model-Pinning Rules

Every review panel in Phase 2 and Phase 4 consists of **four reviewers (2 Claude + 2 Gemini)** collaborating on a shared board so reviewers can challenge each other before the coordinator acts.

1. **Discover live models first:** Before spawning Phase 2 workers on Antigravity, call `swarm(action="models", all=true)` once and map the logical tiers below to exact available model names. Always pass an explicit `model` argument to `swarm(action="add")` so workers never silently inherit an unexpected executor model.
2. **Determine the author's model family (`author_family`):** Identify whether the phase's author (Phase 1 planner or Phase 3 implementer) is **Gemini** or **Claude**. On Antigravity, `swarm(action="status")` reports the coordinator's active model once a swarm exists (on other harnesses, check active model config or state the assumption explicitly; if another family authored the work, default Seat A to Claude and Seat B to Gemini).
3. **Assign the 4 reviewer seats:**
   - **Seat A (`@design-reviewer`) — Design Cogency & Goal Alignment:** Reviews architectural soundness, logical coherence, and alignment with the Intent Contract. Pinned to the **opposite model family's Top-Tier model** from the author:
     - Author is Gemini → **Claude Top-Tier**
     - Author is Claude → **Gemini Top-Tier**
   - **Seat B (`@simplicity-reviewer`) — Simplicity, Elegance & YAGNI Pushback:** Hunts for simpler, cleaner designs and explicitly pushes back on both the author and other reviewers whenever a nit or edge-case fix would add unnecessary abstraction or brittle complexity. Pinned to the **opposite model family's Top-Tier model** from Seat A.
   - **Seats C & D — Two Dynamic Task Specialists:** Choose two concrete specialist roles matched to the task so that, together with Seats A and B, all five focus areas are covered:
     1. Architecture, simplicity & scope discipline (YAGNI)
     2. Correctness, edge cases & failure modes
     3. Security, auth, data safety & performance
     4. Testability, verification & regression coverage
     5. UX / API ergonomics & maintainability
     Pin **one Claude model and one Gemini model** across Seats C & D, sized to the task's risk and complexity.
4. **Unique worker names across phases/passes:** On Antigravity, killed worker names cannot be reused in the same swarm. Suffix every worker by phase (`-p2`, `-p4`) or Phase 5 pass (`-<k>`, e.g., `pre-pr-gate-1`, `drift-checker-1`, `simplicity-veto-1`), keeping all names `<=24` characters.

Read [references/reviewer-roster.md](references/reviewer-roster.md) before spawning Phase 2 or Phase 4 reviewers for exact model-tier resolution, fallback chains, focus-area coverage, and worker brief templates.

---

## Phase 1: Plan & Intent Contract

1. Inspect the relevant repository files, existing conventions, test commands, and git status.
2. Draft a concrete implementation plan covering files to modify/create, data flow, edge cases, and verification steps.
3. Write an **Intent Contract** right inside the plan — this becomes the immutable anchor used to detect scope creep and intent drift in Phase 5b:

```markdown
## Intent Contract
- **Core Goal:** [1–2 sentences describing the exact user outcome]
- **Non-Goals (Out of Scope):** [Explicit boundaries not to cross]
- **Core Invariants:** [Behaviors, contracts, or compatibility guarantees that must remain true]
- **Acceptance Criteria:**
  1. [Concrete, verifiable criterion]
  2. [Concrete, verifiable criterion]
- **Verification Commands:** [Exact test / build / lint commands]
```

4. Note `plan_author_family` (Gemini or Claude) for Phase 2 cross-model pairing.

---

## Phase 2: Swarm Plan Review & Revision

1. Call `swarm(action="models", all=true)`, check `swarm(action="status")` if needed to verify `plan_author_family`, and name the swarm via `swarm(action="title")` (e.g., `tenn-dev: <short-task-name>`).
2. Spawn all 4 plan reviewers concurrently using `swarm(action="add")` with `workspace: "inherit"`, explicit `model` pins, and `-p2` names (`design-reviewer-p2`, `simplicity-reviewer-p2`, `<role-c>-p2`, `<role-d>-p2`). Give each worker a self-contained public brief containing the full plan, the Intent Contract, and its focus mandate — workers start with a clean context and cannot see earlier conversation turns.
3. Wait via `swarm_wait` for all 4 reviewers to post on the board, then mention `@simplicity-reviewer-p2` (Beat 2) to review and push back on any over-engineered suggestions raised by Seats A, C, or D before you finalize revisions.
4. Synthesize the board feedback:
   - Accept genuine design, correctness, security, testability, or ergonomics improvements.
   - Adopt Seat B's simplifications and drop complexity-inducing nits, noting why.
   - Revise the plan and lock the **Intent Contract**.
5. Clean up Phase 2 workers with `swarm(action="kill")` so idle slots do not accumulate toward the 20-worker limit.
6. **Human Checkpoint (default):** Present the revised plan, locked Intent Contract, and a concise summary of reviewer findings + simplicity pushbacks, then pause for user approval before Phase 3. Skip this pause only if the user explicitly asked for an autonomous / end-to-end run.

---

## Phase 3: Implement

1. Choose execution shape based on file boundaries:
   - **Single-stream / tightly coupled edits:** Implement directly in the coordinator's working tree (or a single implementer worker).
   - **Cleanly separable modules (2+ independent file sets):** Spawn parallel implementer workers via `swarm(action="add")` with `workspace: "share"` (each gets an isolated working copy) and explicit non-overlapping file ownership.
2. If you used `workspace: "share"` workers, have each commit to its branch and report its branch/commit SHA, then **merge or cherry-pick every worker's changes into the coordinator branch and verify the integrated diff before calling `swarm(action="kill")`** — killing a worker permanently deletes its workspace. Fall back to single-stream if isolated worktrees are unsupported in the environment.
3. Record `impl_author_family` (the model family that wrote the code; if mixed across parallel workers, note the primary implementer family).
4. Run all deterministic Verification Commands from the Intent Contract (tests, build, typecheck, linter) and fix any failures before entering Phase 4.

---

## Phase 4: Swarm Implementation Review & Revision

1. Ensure the working tree contains the complete integrated diff against the base branch (`git status` and diff clean of accidental artifacts).
2. Spawn a **fresh** 4-reviewer implementation panel (`workspace: "inherit"`, omitting `fork` so reviewers inspect the code with zero author bias) with `-p4` names:
   - Seat A (`@design-reviewer-p4`) pinned cross-family Top-Tier relative to `impl_author_family`.
   - Seat B (`@simplicity-reviewer-p4`) pinned to the opposite Top-Tier family from Seat A.
   - Seats C & D (`@<role-c>-p4`, `@<role-d>-p4`) pinned 1 Claude + 1 Gemini matching the risk profile of the actual diff (per [references/reviewer-roster.md](references/reviewer-roster.md)).
3. Instruct reviewers to inspect the full branch diff (committed, staged, unstaged, and untracked files), surrounding call sites, and test files — not just a summary — and to classify findings as **Critical**, **Major**, or **Minor/Nit**.
4. Wait via `swarm_wait`, mention `@simplicity-reviewer-p4` (Beat 2) to weigh in on proposed fixes that risk brittle complexity, then synthesize and apply accepted revisions.
5. Re-run all Verification Commands to confirm everything passes, then `swarm(action="kill")` the Phase 4 reviewers.

---

## Phase 5: Hybrid Pre-PR Review Loop + Inter-Loop Drift Check

Read [references/phase5-pre-pr-loop.md](references/phase5-pre-pr-loop.md) before starting this phase.

1. **Preflight:** From the target repository root, run `bash <skill-dir>/scripts/preflight_phase5.sh --repo "$(git rev-parse --show-toplevel)"` (pass `--help` first if unsure of flags or exit codes) to inspect git diff scope (including untracked files) and detect whether **CodeRabbit CLI** is installed and authenticated.
2. **Loop** up to **3 passes** by default (configurable by the user; hard ceiling **5**):
   - **Step 5a — Pre-PR Agentic Review:**
     - **Primary (CodeRabbit CLI):** When preflight returns `recommendation.engine == "coderabbit"`, run `recommendation.command` from the repo root (e.g., `coderabbit review --agent --gate major`, with `--include-untracked` if untracked files exist) and allow generous runtime (5–20+ minutes). Never pass `--use-credits` without explicit user confirmation.
     - **Fallback (Native Fresh-Context Adversarial Gate):** When CodeRabbit is unavailable, unauthenticated, rate-limited without credit consent, or running in a remote sandbox, spawn a fresh-context adversarial reviewer (`workspace: "inherit"`, no `fork`) on the **opposite family's Top-Tier model** from `impl_author_family` (per [references/reviewer-roster.md](references/reviewer-roster.md)), paired with available deterministic local scanners.
   - **Step 5a Triage & Resolve:**
     - If `0` unresolved Critical and `0` unresolved Major findings remain (and deterministic checks pass), exit the loop cleanly (see [references/phase5-pre-pr-loop.md](references/phase5-pre-pr-loop.md) for waiver and cap edge cases).
     - Otherwise, resolve all valid Critical and Major findings (rejecting false positives or complexity traps with explicit rationale) and re-run Verification Commands.
   - **Step 5b — Inter-Loop Drift & Intent Check (mandatory after every fix pass):**
     - Spawn a cross-family Drift & Intent check comparing the **current cumulative diff** against the **locked Intent Contract** from Phase 2.
     - Verify: (a) core functionality and all acceptance criteria remain intact, (b) fixes did not widen scope, weaken assertions/tests, or violate invariants, and (c) fixes did not introduce brittle complexity (simplicity veto).
     - If drift is detected, revert or refactor the drifted fix and re-run Verification Commands *before* starting the next 5a review pass.
   - **Stagnation Guard:** If two consecutive passes raise the same finding or oscillate (fixing A breaks B and vice versa), stop immediately and escalate to the user.

---

## Final Delivery Report

Once Phase 5 clears (or stops at the loop cap / escalation), clean up any remaining swarm workers and present a concise report:

```markdown
## tenn-dev Summary
- **Intent Contract:** [Met / Partial — list any open criteria]
- **Model Roster Used:** Planner (`<model>`), Implementer (`<model>`), Reviewers (`A: <model>, B: <model>, C: <model>, D: <model>`)
- **Plan & Impl Review Highlights:** [Key issues caught + notable simplicity/YAGNI pushbacks accepted]
- **Phase 5 Pre-PR Gate:** [Engine used: CodeRabbit CLI / Native Adversarial Gate] — [N] pass(es), [X] Critical/Major resolved, [Y] nits/false positives deferred
- **Drift Check Status:** [Clean / Drift caught & corrected on pass K]
- **Verification:** [Exact commands run + pass/fail status]
- **Remaining Risks / Follow-ups:** [None, or bulleted items for human review]
```

---

## Gotchas

- **Quota 429 deadlocks:** If a model worker hits rate limits (`429 RESOURCE_EXHAUSTED`) or a family's native quota pool is exhausted, follow the failover ladder in [references/reviewer-roster.md](references/reviewer-roster.md): switch same-family via `swarm(action="model")` first, then fall back to an installed local peer-CLI skill/tool for read-only seats with user consent, crossing families only as a last resort (note any local-CLI use or reduced diversity in the final report).
- **Workspace loss on `kill`:** Never `swarm(action="kill")` a `workspace: "share"` or `"branch"` worker before merging its changes into the coordinator's working tree.
- **CodeRabbit `review_skipped` is not a pass:** If `coderabbit review --agent` returns `status: "review_skipped"`, no files were in scope (often because new files are untracked or base branch detection missed). Stage files or pass `--include-untracked` / `--base <branch>` and rerun.
- **No silent paid CodeRabbit credits:** If CodeRabbit returns `status: "awaiting_confirmation"`, never auto-add `--use-credits` — ask the user first or fall back to the Native Adversarial Gate.
- **Fresh context for reviews:** Omit `fork` when spawning Phase 4 reviewers, Phase 5a native adversarial reviewers, and Phase 5b drift checkers so they evaluate the actual diff cold rather than inheriting implementation rationalizations.
