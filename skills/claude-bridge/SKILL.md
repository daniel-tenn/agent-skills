---
name: claude-bridge
description: >-
  Delegate headless code reviews, second opinions, multi-turn discussions, and
  scoped file edits to the user's unmodified local Claude Code CLI (`claude -p`)
  via `scripts/claude_worker.py`. Use when an agent or user wants to consult
  Claude from another harness, run cross-model checks, continue multi-turn
  Claude sessions (`--resume`), run hang-free headless Claude tasks, or fall
  back to a local Claude CLI when a harness's native Claude model is
  rate-limited or unavailable. Don't use when already running inside Claude Code
  for routine tasks where a native subagent suffices, for trivial single-line
  edits that do not need a separate model pass, or when no local `claude` CLI is
  installed.
compatibility: >-
  Requires Python 3.9+ (stdlib only) and an installed, authenticated local
  Claude Code CLI (`claude`) on macOS or Linux. Vendor-agnostic agentskills.io
  skill; includes an optional Google Antigravity swarm proxy reference.
license: MIT
metadata:
  author: daniel-tenn
  version: "1.0.0"
---

# Claude Bridge

Delegate headless tasks to the user's local Claude Code CLI (`claude -p`) via
[scripts/claude_worker.py](scripts/claude_worker.py) with structured JSON
output, explicit permissions, and multi-turn session support.

In the examples below, `<skill-dir>` is the directory containing this `SKILL.md`.
Invoke via `python3 <skill-dir>/scripts/claude_worker.py` so it works even if an
install method does not preserve executable bits.

## Credentials & Terms

This skill invokes only the user's own unmodified local `claude` CLI binary
under their own Anthropic credentials and terms. By default, `claude_worker.py`
passes the environment through unchanged so whatever auth you configured works
(`ANTHROPIC_API_KEY`, Amazon Bedrock, Google Vertex AI, or `claude auth login`).
When used as a quota fallback rather than by explicit user request, confirm once
per session unless the user has opted in (auto-failover applies to read-only
tasks on trusted repos only).

- **Opt-in `--strip-api-key`:** Removes **only** `ANTHROPIC_API_KEY` from the
  subprocess environment (leaving `ANTHROPIC_AUTH_TOKEN`, `ANTHROPIC_BASE_URL`,
  `CLAUDE_CODE_USE_BEDROCK`, `CLAUDE_CODE_USE_VERTEX`, and all other variables
  untouched). Use it when `ANTHROPIC_API_KEY` is set in your shell and you want
  the local `claude` CLI to use its logged-in session instead.

## Guardrails

1. **Preserve user CLI config:** Never pass `--bare`; `claude_worker.py` never
   sets it.
2. **Never ask for secrets in chat:** If `claude` fails authentication, stop and
   ask the user to verify their provider environment or run `claude auth status`
   / `claude auth login` in their own terminal.
3. **Sandbox access:** Local `claude` needs network access to its configured
   endpoint and access to its local credentials/config store (e.g., `~/.claude`
   or OS keychain). If a harness sandbox blocks execution, report the failure to
   the user or use the harness's approved escalation mechanism—do not bypass a
   sandbox automatically.
4. **Mode boundaries (not an OS sandbox):** `--mode readonly` removes
   `Edit`/`Write` tools and adds git inspection commands
   (`git status/diff/log/show`) to `--allowedTools`. Because `--bare` is not
   passed, those rules combine with any `permissions.allow` rules or hooks in
   your user, project, or local Claude settings; `Read`/`Glob`/`Grep` can read
   any path readable by the invoking user, and allowed git commands still accept
   options like `--output` that can write files. Treat `readonly` as an LLM tool
   guardrail, not an OS sandbox—for untrusted repositories or PRs (which may
   include `.claude/settings.json`), run inside an OS sandbox or a throwaway
   worktree without untrusted `.claude/` config. Prefer an isolated worktree for
   `--mode edit`.
5. **Prompt delivery:** Always pass prompts via stdin (heredoc/pipe) or
   `--prompt-file` (resolved relative to the caller's working directory, not
   `--cwd`). Reading from an open non-TTY stdin pipe blocks until EOF and is not
   covered by `--timeout`.

## Output Contract & Exit Codes

Stdout prints one compact JSON line:

```json
{"session_id": "<uuid>", "result": "<reply>", "model": "<resolved-model>", "is_error": false}
```

When `claude` exits non-zero but emits parseable JSON, `claude_worker.py` still
prints that JSON line to stdout and forwards stderr.

| Exit Code | Meaning |
| :--- | :--- |
| `0` | Success (`"is_error": false`) |
| `1` | CLI error with `"is_error": true` on exit `0`, unparseable output, or launch failure |
| `2` | Usage or preflight error (bad flags, missing `claude` binary, empty/missing prompt) |
| `124` | `--timeout` exceeded on the main `claude` invocation (subprocess group terminated; nothing on stdout; no usable `session_id`; `--help` probing is capped separately at `min(15s, timeout)`) |
| `130` | Interrupted (`SIGINT`) |
| `128+N` / other | Killed by signal `N`, or `claude`'s own non-zero exit code |

## Direct Invocation

Omit `--model` to use your local `claude` CLI default / `ANTHROPIC_MODEL`, or
pass any alias or full model ID accepted by `claude --model` (e.g., `opus`,
`sonnet`, `haiku`, or a pinned/provider model ID).

### 1. Single-Shot Cold Pass (`--stateless`, Read-Only)

```bash
python3 <skill-dir>/scripts/claude_worker.py \
  --model opus \
  --effort high \
  --mode readonly \
  --stateless \
  --cwd /path/to/repo <<'EOF'
Review the current git diff for security bugs and spec drift.
EOF
```

For large diffs or plans, pass `--prompt-file /path/to/prompt.txt` instead of
stdin. Read-only mode enforces `--permission-mode dontAsk`,
`--tools "Read,Glob,Grep,Bash"`, and
`--allowedTools "Read,Glob,Grep,Bash(git status *),Bash(git diff *),Bash(git log *),Bash(git show *)"`,
and rejects `--allow`.

### 2. Multi-Turn Conversation (`--resume <session_id>`)

Omit `--stateless` on Turn 1, read `session_id` from stdout JSON, and pass
`--resume <session_id>` on follow-up turns. `claude_worker.py` always re-passes
`--permission-mode`, `--tools`, and `--allowedTools` on `--resume` (because
`claude -p --resume` does not restore prior permission flags).

```bash
python3 <skill-dir>/scripts/claude_worker.py \
  --model opus \
  --mode readonly \
  --cwd /path/to/repo \
  --resume "<session_id>" <<'EOF'
Counter-argument on point #2: we guarantee idempotency upstream. Does that hold?
EOF
```

### 3. Scoped Read-Write Edit Mode (`--mode edit`)

Enables `--permission-mode acceptEdits`, `--permission-prompts none` (when
supported by the installed CLI), and `--tools "Read,Glob,Grep,Edit,Write,Bash"`.
File tools are allowed (`acceptEdits` also covers common in-directory file
operations); allowlist extra `Bash` commands such as test runners or build tools
via repeatable `--allow` flags (bare `Bash`, empty/wildcard-only patterns such
as `*` or `Bash(*)`, commas, control chars, and whitespace outside parentheses
are rejected; these rules also combine with your configured Claude settings).
There is no read-only `--allow` escape hatch—use `--mode edit` with
`--allow "Bash(pytest *)"` when test execution is needed.

```bash
python3 <skill-dir>/scripts/claude_worker.py \
  --model sonnet \
  --mode edit \
  --cwd /path/to/worktree \
  --timeout 300 \
  --allow "Bash(pytest *)" <<'EOF'
Implement the parser fix in src/parser.py and run pytest to verify.
EOF
```

Add `--strip-api-key` to any invocation above when you want to unset
`ANTHROPIC_API_KEY` for that call. Re-pass all active flags (`--model`,
`--mode`, `--effort`, `--cwd`, `--allow`, `--timeout`, `--strip-api-key`) on
`--resume`.

## When to Use `--stateless` vs `--resume`

| Use Case | Flag | Why |
| :--- | :--- | :--- |
| Cold reviews, independent audits, drift checks | `--stateless` | Avoids anchoring bias and does not persist prompts/diffs to disk. |
| Multi-turn debates, iterative reviews, iterative coding | Stateful (`--resume <session_id>`) | Preserves full conversation state across turns without resending history (persists session on disk). |

## Optional Harness Integration

- **Google Antigravity swarm board proxy:** See
  [references/agy-swarm-proxy.md](references/agy-swarm-proxy.md) for running a
  headless Claude participant on an Antigravity swarm board via a thin relay
  worker (including opt-in failover and failback when native Claude quota is
  unavailable).
