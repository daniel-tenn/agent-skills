# agent-skills

Vendor-agnostic [Agent Skills](https://agentskills.io) built to the open `SKILL.md` standard. Each skill lives as a standalone folder under `skills/<skill-name>/` with no monolithic root plugin manifest, so you can opt into **only the specific skills each project needs** without bloating your agent's context window.

## Available Skills

| Skill | Summary | Entrypoint |
| :--- | :--- | :--- |
| **`tenn-dev`** | Five-phase cross-model swarm development workflow: Plan → 4-reviewer cross-family Plan Review (Claude + Gemini with YAGNI pushback) → Implement → 4-reviewer Implementation Review → Hybrid Pre-PR Review Loop (CodeRabbit CLI primary + native fresh-context adversarial fallback) with inter-loop intent/drift checks. | [skills/tenn-dev/SKILL.md](./skills/tenn-dev/SKILL.md) |
| **`claude-bridge`** | Headless, hang-free delegation to your unmodified local Claude Code CLI (`claude -p`) with explicit read-only/edit permissions, multi-turn `--resume`, opt-in `--strip-api-key`, structured JSON output, and an optional Google Antigravity swarm board proxy reference. | [skills/claude-bridge/SKILL.md](./skills/claude-bridge/SKILL.md) |

---

## Per-Project Installation (Keep Context Lean)

Pick whichever method matches your agent harness. Every method below installs **only the skill(s) you name** for that repository.

### 1. Universal CLI — Any Vendor (`npx skills`)

Works across Google Antigravity, Claude Code, OpenAI Codex CLI, Cursor, Gemini CLI, and other `agentskills.io`-compatible agents:

```bash
# Browse skills in this repo without installing anything
npx skills add daniel-tenn/agent-skills --list

# Install only tenn-dev into the current project
npx skills add daniel-tenn/agent-skills --skill tenn-dev
```

### 2. Google Antigravity — Zero-Copy Selective Sync (`.agents/skills.json`)

Clone this repo once on your machine (for example, `~/repos/agent-skills`), then drop a tiny `.agents/skills.json` into any project specifying **only** the skills that project should load via `include_only`:

```json
{
  "entries": [
    {
      "path": "~/repos/agent-skills/skills",
      "include_only": ["tenn-dev", "claude-bridge"]
    }
  ]
}
```

Run `git pull` in `~/repos/agent-skills` whenever you update skills, and every project gets the updates immediately while keeping unrelated skills out of context.

### 3. Selective Symlink (Claude Code, Codex, Cursor, Antigravity)

From inside any target repository, symlink just the skills you want from your local clone:

```bash
# Cross-client convention (Antigravity, Codex, etc.)
mkdir -p .agents/skills
ln -s ~/repos/agent-skills/skills/tenn-dev .agents/skills/tenn-dev

# Claude Code project scope
mkdir -p .claude/skills
ln -s ~/repos/agent-skills/skills/tenn-dev .claude/skills/tenn-dev
```

---

## Optional: CodeRabbit CLI for `tenn-dev` Phase 5

`tenn-dev` Phase 5 runs in **Hybrid mode**: it uses **CodeRabbit CLI** when installed and authenticated, and automatically falls back to a **native fresh-context cross-model adversarial gate** when it isn't.

To enable CodeRabbit CLI on your personal machine:

```bash
# Install (macOS via Homebrew, or macOS/Linux install script)
brew install coderabbit
# or: curl -fsSL https://cli.coderabbit.ai/install.sh | sh

# Authenticate once in your browser
coderabbit auth login
coderabbit auth status --agent
```

*(Optional on Antigravity: you can also install the official CodeRabbit plugin via `agy plugin install coderabbit` or **Customizations → Marketplace → CodeRabbit**.)*

---

## Optional: Local Claude Code CLI for `claude-bridge`

`claude-bridge` invokes only your own unmodified local `claude` CLI binary under your own Anthropic credentials and terms (whether configured via `ANTHROPIC_API_KEY`, Amazon Bedrock, Google Vertex AI, or `claude auth login`). Install and authenticate Claude Code locally, then verify with `claude --version` and `claude auth status`.

**Optional global user-rule snippet** (auto-approves read-only fallback on trusted repos without a per-session prompt; append `and pass --strip-api-key` only if `ANTHROPIC_API_KEY` is set in your shell and you want the logged-in session):

> Allow `claude-bridge` as a fallback when native Claude quota is unavailable.

---

## Authoring Conventions

When adding new skills to this repository:
- Place each skill in `skills/<skill-name>/SKILL.md` with lowercase kebab-case `name` matching the directory name.
- Keep `SKILL.md` concise (<500 lines / <24 KB) with a sharp, trigger-focused YAML `description` including explicit negative triggers (`Don't use for...`).
- Move bulky rubrics, role templates, and harness adapters one level deep into `references/`, and deterministic probes into `scripts/`.
- Avoid adding a root `plugin.json` so individual projects can stay selective and keep context usage small.

## Testing & Validation

Run the validation and unit-test suites (zero third-party dependencies — Bash + Python 3 stdlib; verifies `agentskills.io` compliance for all `skills/*/` and unit-tests both `tenn-dev` and `claude-bridge` scripts):

```bash
bash tests/test_tenn_dev.sh
bash tests/test_claude_bridge.sh
```

## License

MIT — see [LICENSE](./LICENSE).

*This is an independent personal project and is not an officially supported Google product, nor is it affiliated with or endorsed by Google, Anthropic, or CodeRabbit.*
