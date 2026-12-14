# Cross-Vendor Execution Adapters

`tenn-dev` is authored to the open Agent Skills specification (`agentskills.io`) so it works across coding agents while taking full advantage of each platform's multi-agent capabilities.

## Capability Map

| Platform | Parallel Reviewers (Phases 2 & 4) | Cross-Family Model Pinning (Claude + Gemini) | Parallel Implementation (Phase 3) | Phase 5 Pre-PR Loop |
| :--- | :--- | :--- | :--- | :--- |
| **Google Antigravity** *(Primary)* | Native `swarm` tool + shared board | Native via `swarm(action="models")` + explicit `model` pins (or consented local peer-CLI fallback for read-only seats if a native pool is exhausted) | `swarm(action="add", workspace="share")` | CodeRabbit CLI primary / Native cross-family `swarm` fallback |
| **Claude Code** | Agent Teams (shared mailbox) or parallel `Task` subagents | Hybrid via headless `agy -p` / `gemini -p` for Gemini seats, or Claude-tier fallback | `Task` subagents with `isolation: "worktree"` | CodeRabbit CLI primary / `/code-review` or fresh `Task` fallback |
| **OpenAI Codex CLI** | Parallel subagents | Hybrid via headless `claude -p` and `agy -p` / `gemini -p`, or Codex-only fallback | Isolated git worktrees | CodeRabbit CLI primary / `/review` or fresh subagent fallback |
| **Gemini CLI / Cursor / Other** | Parallel subagents or sequential fresh-context review passes | Hybrid via installed peer CLIs (`claude -p`, `agy -p`, `codex`), or single-vendor fallback | Sequential or worktree-isolated subagents | CodeRabbit CLI primary / fresh-context adversarial pass fallback |

---

## 1. Google Antigravity (Primary Native Mode)

No adaptation required — follow `SKILL.md` directly:
- Call `swarm(action="models", all=true)` before Phase 2 and `swarm(action="status")` to verify the coordinator's active model.
- Pin explicit `model` names on every `swarm(action="add")` call for Seats A, B, C, and D.
- Use `workspace: "inherit"` for all reviewers and drift checkers; use `workspace: "share"` only for parallel Phase 3 implementers touching separate files.
- Always commit and merge/cherry-pick `workspace: "share"` changes back into the coordinator branch before calling `swarm(action="kill")`.
- Follow the quota failover ladder in [reviewer-roster.md](reviewer-roster.md#1-live-model-resolution--fallbacks): try same-family `swarm(action="model")` first (preserving worker state); if an entire native model family's quota is exhausted, use an installed local peer-CLI skill/tool (e.g., wrapping `claude -p`) for read-only reviewer/drift seats with user consent and note `via local CLI` in the Final Delivery Report (never auto-handoff `workspace: "share"` edit workers).

---

## 2. Claude Code Adapter

When running inside Claude Code (where the Antigravity `swarm` tool is not present):

### Cross-Family Model Pairing
1. **Check for peer Gemini CLIs first (read-only):** Run `command -v agy` or `command -v gemini` (check `<cli> --help` for current non-interactive / read-only flags).
   - If `agy` is installed and authenticated, invoke Gemini reviewer seats headlessly with a standalone read-only prompt in the repo directory, selecting **Gemini Top-Tier** and **Gemini Dynamic** models per [reviewer-roster.md](reviewer-roster.md).
   - If `gemini` CLI is installed and authenticated, invoke it non-interactively for the Gemini seats.
2. **Claude-Only Fallback:** If no Gemini CLI is available locally:
   - Run all 4 reviewer seats via **Claude Agent Teams** (preferred when enabled, for shared-board Beat 2 simplicity pushback) or parallel `Task` subagents.
   - Pin top-tier seats (Seat A `@design-reviewer` and Seat B `@simplicity-reviewer`) to `opus` and dynamic specialists (Seats C & D) to `sonnet` (or `opus` for high-risk security/concurrency).
   - Simulate Beat 2 simplicity pushback by passing the collected findings of Seats A, C, and D into Seat B's second pass before applying revisions.
   - Explicitly note `Single-vendor fallback (Claude-only; no Gemini CLI detected)` in the Final Delivery Report.

### Phase 3 & Phase 5 Mapping
- **Phase 3 parallel edits:** Use `Task` subagents with `isolation: "worktree"` (or implement sequentially if tightly coupled), merging worktree branches before cleanup.
- **Phase 5a:** Run `bash <skill-dir>/scripts/preflight_phase5.sh --repo "$(git rev-parse --show-toplevel)"`. Use `recommendation.command` (`coderabbit review ...`) if ready; otherwise spawn a fresh read-only `Task` subagent (or invoke `agy -p` if available for true cross-family review; `/code-review` is an interactive-only alternative) with zero shared history.
- **Phase 5b Drift Check:** Run a fresh `Task` subagent (or `agy -p` cross-family call) using the Drift Check brief in [phase5-pre-pr-loop.md](phase5-pre-pr-loop.md#5-phase-5b-inter-loop-drift--intent-check).

---

## 3. OpenAI Codex CLI Adapter

When running inside Codex CLI:
1. **Check for peer CLIs:** Check `command -v claude` and `command -v agy` (or `command -v gemini`); inspect `<cli> --help` for current non-interactive read-only flags.
   - If both are available and authenticated, delegate Claude seats via `claude -p` (read-only) and Gemini seats via `agy -p` / `gemini -p` to preserve full Claude + Gemini cross-family diversity.
   - If only one or neither is available, run the 4 distinct reviewer personas as fresh Codex subagents and record the fallback in the Final Delivery Report.
2. **Beat 2 Simplicity Pushback:** After collecting findings from Seats A, C, and D, run Seat B with all three outputs attached so it can push back on over-engineering before you revise.
3. **Phase 5a:** Run `bash <skill-dir>/scripts/preflight_phase5.sh --repo "$(git rev-parse --show-toplevel)"`. Prefer `recommendation.command` (`coderabbit review ...`); fall back to a fresh-context read-only adversarial subagent or cross-vendor peer CLI (Codex `/review` is an interactive-only alternative).
4. **Phase 5b Drift Check:** Run a fresh-context subagent using the Drift Check brief in [phase5-pre-pr-loop.md](phase5-pre-pr-loop.md#5-phase-5b-inter-loop-drift--intent-check).

---

## 4. Gemini CLI, Cursor & Other `agentskills.io` Agents

When running on a harness without a native multi-model swarm board:
1. Preserve the **exact 5-phase sequence**, the **Intent Contract**, the **4 distinct reviewer mandates**, the **Beat 2 simplicity pushback pass**, and the **Phase 5a/5b loop**.
2. **Cross-family peer check:** Check `command -v claude` (when not on Claude) and `command -v agy` / `command -v gemini` (when not on Gemini); if available and authenticated, check `<cli> --help` and delegate opposite-family reviewer seats read-only to preserve Claude + Gemini diversity.
3. If subagents are supported, run Seats A, C, and D in parallel in fresh contexts, then pass their combined findings to Seat B (`@simplicity-reviewer`) for Beat 2 pushback.
4. If only a single sequential agent loop is available, execute each seat as an explicit, isolated review pass (reading only the artifact/diff and its role mandate) and note `Sequential single-vendor fallback` in the Final Delivery Report.
5. For Phase 5a, always run `bash <skill-dir>/scripts/preflight_phase5.sh --repo "$(git rev-parse --show-toplevel)"` first so CodeRabbit CLI is used whenever installed and authenticated on the user's machine.
