# Reviewer Roster, Model Pinning & Board Briefs

## Contents
1. [Live Model Resolution & Fallbacks](#1-live-model-resolution--fallbacks)
2. [Cross-Family Seat Assignment Matrix](#2-cross-family-seat-assignment-matrix)
3. [Focus-Area Coverage & Dynamic Specialist Selection](#3-focus-area-coverage--dynamic-specialist-selection)
4. [Two-Beat Board Synthesis Protocol](#4-two-beat-board-synthesis-protocol)
5. [Phase 2 Plan Review Brief Templates](#5-phase-2-plan-review-brief-templates)
6. [Phase 4 Implementation Review Brief Templates](#6-phase-4-implementation-review-brief-templates)

---

## 1. Live Model Resolution & Fallbacks

This section is the single source of truth for model-tier resolution. Antigravity's model catalog evolves over time, so never hardcode unverified model IDs blindly. At the start of Phase 2, run `swarm(action="models", all=true)` once and select the highest-capability live model matching each logical tier (matching exact model ID or display name):

| Logical Target | Primary Pin (Capability Rule & Current Example) | Fallback 1 | Fallback 2 |
| :--- | :--- | :--- | :--- |
| **Claude Top-Tier** | Highest Claude Opus at highest reasoning effort *(e.g. `claude-opus-5-5-high`)* | Claude Opus (next-highest effort) | Claude Sonnet (highest effort, e.g. `claude-sonnet-5-5-high`) |
| **Gemini Top-Tier** | Highest Gemini flagship at highest reasoning effort *(e.g. `gemini-4-neon-xhigh`)* | Gemini flagship (High, e.g. `gemini-4-neon-high`) | Gemini secondary flagship (highest effort, e.g. `gemini-4-carbon-high`) |
| **Claude Dynamic** | Claude Sonnet (High / Medium, e.g. `claude-sonnet-5-5-high`) — or Claude Top-Tier for security/critical paths | Claude Sonnet (default/medium) | Highest available Claude model |
| **Gemini Dynamic** | Gemini flagship (High / Medium, e.g. `gemini-4-neon-high`) — or Carbon for deep systems / Hydrogen for fast test/ergonomics checks | Gemini flagship (default) | Gemini Hydrogen (High) |

### Quota & 429 Failover Rules
- Always pass an explicit `model` on every `swarm(action="add")` call.
- If a worker pauses due to `429 RESOURCE_EXHAUSTED` or model unavailability (or the initial `swarm(action="models", all=true)` check shows a family's native quota exhausted):
  1. For native same-family switches, pin the fallback model at `add` (upfront) or call `swarm(action="model", name="<worker>", model="<fallback>")` (mid-flight) to preserve its conversation state instead of killing and re-spawning.
  2. Stay within the **same model family** first (e.g., Claude Top-Tier → Claude Sonnet High) so cross-family diversity is preserved.
  3. If the entire native provider pool is exhausted, use an installed local peer-CLI skill/tool for a read-only reviewer seat in that family with user consent (see [vendor-adapters.md](vendor-adapters.md)), noting `via local CLI` in the Final Delivery Report.
  4. Only cross to the other family if no native or consented local peer-CLI option is available — and explicitly flag the degraded diversity in the Final Delivery Report.

---

## 2. Cross-Family Seat Assignment Matrix

Always compute Seat A from the **author of the current artifact** (`plan_author_family` for Phase 2, `impl_author_family` for Phase 4; on Antigravity, call `swarm(action="status")` to verify the coordinator's active model):

| Author Family | Seat A (`@design-reviewer`) | Seat B (`@simplicity-reviewer`) | Seat C (Dynamic Specialist 1) | Seat D (Dynamic Specialist 2) | Total Diversity |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **Gemini** | **Claude Top-Tier** | **Gemini Top-Tier** | **1 Claude Dynamic** | **1 Gemini Dynamic** | 2 Claude + 2 Gemini |
| **Claude** | **Gemini Top-Tier** | **Claude Top-Tier** | **1 Claude Dynamic** | **1 Gemini Dynamic** | 2 Claude + 2 Gemini |
| **Other (e.g. GPT)** | **Claude Top-Tier** | **Gemini Top-Tier** | **1 Claude Dynamic** | **1 Gemini Dynamic** | 2 Claude + 2 Gemini |

*Mixed-family parallel Phase 3 implementation:* If multiple workers from both families wrote code in Phase 3, use the family that authored the largest or most architecturally central slice as `impl_author_family`. Because Seats A and B always include both top-tier families, both families still review the entire diff.

---

## 3. Focus-Area Coverage & Dynamic Specialist Selection

Every Phase 2 and Phase 4 panel must cover all **five focus areas** across the four seats:

1. **Architecture, simplicity & scope discipline (YAGNI)** → Owned by **Seat A** (architecture, cogency, goal alignment) + **Seat B** (simplicity, elegance, YAGNI pushback).
2. **Correctness, edge cases & failure modes** → Primary owner: **Seat C or D** (reinforced by Seat A).
3. **Security, auth, data safety & performance** → Primary owner: **Seat C or D**.
4. **Testability, verification & regression coverage** → Primary owner: **Seat C or D**.
5. **UX / API ergonomics & maintainability** → Primary owner: **Seat C or D** (reinforced by Seat B).

### Picking Dynamic Roles for Seats C & D
Bundle the four remaining focus areas (#2–#5) into **two high-signal specialist roles** tailored to the task (always assigning one Claude model and one Gemini model):

| Task Shape | Suggested Seat C | Suggested Seat D |
| :--- | :--- | :--- |
| **Backend / API / Auth / Data** | `@security-perf` (Security, auth, data safety, perf, concurrency) | `@correctness-tests` (Edge cases, failure modes, testability, API ergonomics) |
| **Frontend / UI / CLI / Developer Tool** | `@ux-ergonomics` (UX/API ergonomics, maintainability, accessibility, state edges) | `@correctness-sec` (Correctness, security/XSS/input safety, test & regression coverage) |
| **Core Refactor / Infra / Migration** | `@reliability-edges` (Failure modes, rollback/compatibility, race conditions, perf) | `@verification-ux` (Testability, regression coverage, security hygiene, maintainer ergonomics) |
| **High-Risk Security / Payments / Crypto** | `@security-auditor` *(Claude or Gemini Top-Tier)* (Threat model, authz, data integrity, perf) | `@correctness-tests` *(Opposite family)* (Edge cases, invariants, exhaustive test coverage, API clarity) |

Name each worker after its chosen role plus its phase suffix (`-p2` for Phase 2, `-p4` for Phase 4), staying within 24 characters (e.g., `design-reviewer-p2`, `simplicity-reviewer-p4`, `security-perf-p4`, `correctness-tests-p4`). Antigravity rejects reusing killed names in the same swarm.

---

## 4. Two-Beat Board Synthesis Protocol

Using a shared board lets reviewers catch each other's blind spots before the coordinator edits anything:

1. **Beat 1 (Independent Review):** Spawn all 4 reviewers in parallel (`workspace: "inherit"`, no `fork`). Each posts structured findings with severity (`Critical`, `Major`, `Minor/Nit`) and concrete file/section references, tagging `@coordinator` on Antigravity. Wait without polling `read_board` until all 4 Beat 1 reviews arrive (on Antigravity, `post_message`/`read_board`/`swarm_wait` activate after the first `swarm(action="add")` turn; end a user-initiated turn with a brief status reply to park on the board, and use `swarm_wait` on subsequent board-wakeup turns).
2. **Beat 2 (Simplicity Pushback Pass):** Once Seats A, C, and D have posted, post a message mentioning `@simplicity-reviewer-p2` (or `@simplicity-reviewer-p4` in Phase 4) to wake it on the board so it reviews all proposed changes from Seats A/C/D and flags where a suggested fix or defensive edge-case guard would add disproportionate complexity, abstraction churn, or brittleness.
3. **Coordinator Synthesis:**
   - Resolve all valid **Critical** and **Major** issues.
   - Where Seat B pushes back on another reviewer's suggestion, weigh real risk vs. complexity cost and record the decision explicitly (either accept the simpler alternative or document why the extra guard is truly required).
   - Never apply every nit reflexively; keep the diff tight and faithful to the Intent Contract.

---

## 5. Phase 2 Plan Review Brief Templates

Keep briefs self-contained (workers cannot read prior chat turns). Include the **Intent Contract**, the **Draft Plan**, and the relevant **Key Files to Inspect**.

### Seat A — `design-reviewer-p2` (Plan)
```markdown
You are `@design-reviewer-p2` (Seat A) in Phase 2 (Plan Review).
Inspect the Intent Contract, Draft Plan, and relevant repo files listed below.

Mandate:
- Evaluate overall design cogency, architectural soundness, and internal logic.
- Verify strict alignment with the Intent Contract (Core Goal, Non-Goals, Core Invariants, Acceptance Criteria).
- Flag missing assumptions, hidden coupling, migration/compatibility hazards, or gaps where the plan fails to achieve the goal.

Output format on the board (tag `@coordinator` when done on Antigravity):
1. Verdict: APPROVE | REVISE
2. Findings grouped by severity (Critical / Major / Minor) with concrete rationale and proposed plan adjustments.
3. Intent Contract check: note any ambiguity in acceptance criteria or non-goals.

[Paste Intent Contract, Draft Plan, and relevant file paths]
```

### Seat B — `simplicity-reviewer-p2` (Plan)
```markdown
You are `@simplicity-reviewer-p2` (Seat B) in Phase 2 (Plan Review).
Inspect the Intent Contract, Draft Plan, and relevant repo files listed below.

Mandate:
- Hunt for simpler, more elegant designs that achieve the exact same Intent Contract with fewer moving parts, abstractions, or file touches.
- Enforce YAGNI and scope discipline against the Non-Goals.
- Beat 1 → Beat 2 flow: Post your Beat 1 review immediately (tagging `@coordinator` on Antigravity). When the coordinator pings `@simplicity-reviewer-p2` for Beat 2 after Seats A, C, and D finish, review their proposals and explicitly push back (tagging them with `@name`) whenever a nitpick or hypothetical edge-case fix would introduce unnecessary or brittle complexity.

Output format on the board:
1. Simplification opportunities (with concrete simpler alternatives).
2. Complexity/scope warnings on the draft plan.
3. (Beat 2 follow-up when pinged) Pushback on other reviewers' suggestions.

[Paste Intent Contract, Draft Plan, and relevant file paths]
```

### Seats C & D — Dynamic Specialists (Plan)
```markdown
You are `@<role-name>-p2` (Seat <C|D>) in Phase 2 (Plan Review).
Assigned focus areas: <list exact focus areas from #2–#5>.

Mandate:
- Inspect the Intent Contract, Draft Plan, and relevant repo files.
- Identify concrete risks, missing edge cases, security/perf pitfalls, testability gaps, or ergonomics/maintainability flaws within your assigned focus areas.
- Propose minimal, targeted plan fixes — avoid speculative boilerplate outside the Intent Contract.

Output format on the board (tag `@coordinator` when done on Antigravity):
1. Verdict: APPROVE | REVISE
2. Findings grouped by severity (Critical / Major / Minor) with concrete trigger scenarios and suggested plan edits.

[Paste Intent Contract, Draft Plan, and relevant file paths]
```

---

## 6. Phase 4 Implementation Review Brief Templates

Spawn fresh workers (do **not** pass `fork`) with `-p4` names. Before instantiating the briefs below, resolve `<base_ref>` to the local base branch (e.g. `main`) or `origin/<base_branch>` when the local ref is absent, so every reviewer inspects the exact cumulative branch diff (`git diff "$(git merge-base <base_ref> HEAD)"` plus untracked files from `git ls-files --others --exclude-standard`).

### Seat A — `design-reviewer-p4` (Implementation)
```markdown
You are `@design-reviewer-p4` (Seat A) in Phase 4 (Implementation Review).
Read the full branch diff (`git status`, `git diff "$(git merge-base <base_ref> HEAD)"`, and untracked files from `git ls-files --others --exclude-standard`) plus surrounding call sites in the repo.

Mandate:
- Verify the implementation matches the locked Intent Contract and approved plan cleanly and logically.
- Check for subtle architectural mismatches, broken invariants, half-finished refactors, or drift from original intent.

Output format on the board (tag `@coordinator` when done on Antigravity):
1. Verdict: APPROVE | REVISE
2. Findings grouped by severity (Critical / Major / Minor) with `file:line`, why it matters, and minimal fix direction.

[Paste locked Intent Contract, <base_ref>, and Verification Command results]
```

### Seat B — `simplicity-reviewer-p4` (Implementation)
```markdown
You are `@simplicity-reviewer-p4` (Seat B) in Phase 4 (Implementation Review).
Read the full branch diff (`git status`, `git diff "$(git merge-base <base_ref> HEAD)"`, and untracked files from `git ls-files --others --exclude-standard`).

Mandate:
- Identify unnecessary abstractions, redundant branching, dead code, over-defensive boilerplate, or churn that obscures intent.
- Propose cleaner, more idiomatic simplifications where they materially improve readability/maintainability.
- Beat 1 → Beat 2 flow: Post your Beat 1 review immediately (tagging `@coordinator` on Antigravity). When the coordinator pings `@simplicity-reviewer-p4` for Beat 2 after Seats A, C, and D finish, review their posts and explicitly push back when a suggested nit or edge-case fix would create brittle or disproportionate complexity.

Output format on the board:
1. Concrete simplifications (`file:line` + cleaner approach).
2. (Beat 2 follow-up when pinged) Pushback on over-engineered findings from other reviewers.

[Paste locked Intent Contract and <base_ref>]
```

### Seats C & D — Dynamic Specialists (Implementation)
```markdown
You are `@<role-name>-p4` (Seat <C|D>) in Phase 4 (Implementation Review).
Assigned focus areas: <list exact focus areas from #2–#5>.
Read the full branch diff (`git status`, `git diff "$(git merge-base <base_ref> HEAD)"`, and untracked files from `git ls-files --others --exclude-standard`), related call sites, and tests.

Mandate:
- Hunt for concrete bugs, unhandled failure modes, security/auth/data/perf issues, missing or weak tests, and API/UX ergonomics flaws in your assigned focus areas.
- Ground every finding in exact `file:line` evidence and a realistic failure scenario. Avoid style nits unless they hide a real bug.

Output format on the board (tag `@coordinator` when done on Antigravity):
1. Verdict: APPROVE | REVISE
2. Findings grouped by severity (Critical / Major / Minor) with `file:line`, failure scenario, and minimal fix.

[Paste locked Intent Contract, <base_ref>, and Verification Command results]
```
