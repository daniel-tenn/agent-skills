#!/usr/bin/env bash
# Hermetic unit-test suite for skills/claude-bridge (Bash + Python 3 stdlib).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)"
WORKER="$REPO_ROOT/skills/claude-bridge/scripts/claude_worker.py"
SKILL_DIR="$REPO_ROOT/skills/claude-bridge"

if ! command -v python3 >/dev/null 2>&1 || ! REAL_PYTHON3="$(python3 -c 'import json, sys; print(sys.executable)' 2>/dev/null)"; then
  echo "Error: working python3 with stdlib json is required to run tests/test_claude_bridge.sh" >&2
  exit 1
fi

exec "$REAL_PYTHON3" -B - "$WORKER" "$SKILL_DIR" <<'PY'
import ast
import json
import os
import shlex
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

WORKER = Path(sys.argv[1]).resolve()
SKILL_DIR = Path(sys.argv[2]).resolve()

MOCK_CLAUDE_PY = r"""
import json
import os
import subprocess
import sys
import time
from pathlib import Path

state_dir = Path(os.environ["MOCK_STATE_DIR"])
state_dir.mkdir(parents=True, exist_ok=True)

if "--help" in sys.argv[1:]:
    with (state_dir / "help_count.txt").open("a", encoding="utf-8") as fh:
        fh.write("help\n")
    (state_dir / "help_env.json").write_text(
        json.dumps(dict(os.environ)), encoding="utf-8"
    )
    sys.stdout.write(os.environ.get("MOCK_HELP_TEXT", ""))
    sys.stdout.flush()
    raise SystemExit(int(os.environ.get("MOCK_HELP_RC", "0")))

stdin_text = sys.stdin.buffer.read().decode("utf-8", errors="replace")
record = {
    "argv": sys.argv[1:],
    "stdin": stdin_text,
    "cwd": os.path.realpath(os.getcwd()),
    "env": dict(os.environ),
}
(state_dir / "last_call.json").write_text(
    json.dumps(record, ensure_ascii=False), encoding="utf-8"
)

marker = os.environ.get("MOCK_SPAWN_MARKER")
if marker:
    delay = float(os.environ.get("MOCK_SPAWN_DELAY", "1.5"))
    started = os.environ.get("MOCK_SPAWN_STARTED", "")
    ignore_sigterm = os.environ.get("MOCK_SPAWN_IGNORE_SIGTERM", "0") == "1"
    subprocess.Popen(
        [
            sys.executable,
            "-B",
            "-c",
            (
                "import pathlib, signal, sys, time; "
                "(signal.signal(signal.SIGTERM, signal.SIG_IGN) if sys.argv[4] == '1' else None); "
                "(pathlib.Path(sys.argv[3]).write_text('started', encoding='utf-8') if sys.argv[3] else None); "
                "time.sleep(float(sys.argv[2])); "
                "pathlib.Path(sys.argv[1]).write_text('alive', encoding='utf-8')"
            ),
            marker,
            str(delay),
            started,
            "1" if ignore_sigterm else "0",
        ],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )

sleep_s = float(os.environ.get("MOCK_SLEEP", "0"))
if sleep_s > 0:
    time.sleep(sleep_s)

kill_sig = os.environ.get("MOCK_KILL_SIG")
if kill_sig:
    os.kill(os.getpid(), int(kill_sig))

stderr_file = os.environ.get("MOCK_STDERR_FILE")
if stderr_file:
    stderr_bytes = Path(stderr_file).read_bytes()
else:
    stderr_bytes = os.environ.get("MOCK_STDERR", "").encode("utf-8")
if stderr_bytes:
    sys.stderr.buffer.write(stderr_bytes)
    sys.stderr.buffer.flush()

default_stdout = json.dumps(
    {
        "type": "result",
        "session_id": "sess-default",
        "result": "ok",
        "is_error": False,
        "modelUsage": {"claude-opus-4-6": {"outputTokens": 42}},
    },
    ensure_ascii=False,
)
stdout_file = os.environ.get("MOCK_STDOUT_FILE")
if stdout_file:
    stdout_bytes = Path(stdout_file).read_bytes()
else:
    stdout_bytes = os.environ.get("MOCK_STDOUT", default_stdout).encode("utf-8")
sys.stdout.buffer.write(stdout_bytes)
sys.stdout.buffer.flush()
raise SystemExit(int(os.environ.get("MOCK_RC", "0")))
"""

DEFAULT_HELP_TEXT = (
    "Usage: claude [options]\n\n"
    "Options:\n"
    "  -p, --print                        Print response and exit\n"
    "  --effort <level>                   Reasoning effort level\n"
    "  --permission-prompts <mode>        Permission prompt handling\n"
)


class ClaudeBridgeTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(os.path.realpath(tempfile.mkdtemp(prefix="claude-bridge-test.")))
        self.home_dir = self.tmp / "home"
        self.home_dir.mkdir()
        self.min_bin = self.tmp / "min-bin"
        self.min_bin.mkdir()
        self.mock_bin = self.tmp / "mock-bin"
        self.mock_bin.mkdir()
        self.state_dir = self.tmp / "state"
        self.state_dir.mkdir()
        self.work_dir = self.tmp / "work"
        self.work_dir.mkdir()

        # Minimal hermetic PATH containing only python3 + env (never host claude).
        os.symlink(sys.executable, self.min_bin / "python3")
        env_bin = shutil.which("env")
        self.assertIsNotNone(env_bin, "POSIX env binary required on PATH")
        os.symlink(env_bin, self.min_bin / "env")

        self.base_path = str(self.min_bin)
        self.mock_path = f"{self.mock_bin}:{self.min_bin}"

        # Fail-fast precondition: host claude must be completely unreachable.
        self.assertIsNone(
            shutil.which("claude", path=self.base_path),
            "Precondition failed: base_path leaked host claude",
        )
        self.assertFalse(
            (self.home_dir / ".local" / "bin" / "claude").exists(),
            "Precondition failed: isolated HOME contains claude",
        )

        self.mock_script = self.tmp / "mock_claude.py"
        self.mock_script.write_text(MOCK_CLAUDE_PY, encoding="utf-8")
        self._install_mock_shim(self.mock_bin / "claude")

    def tearDown(self) -> None:
        shutil.rmtree(self.tmp, ignore_errors=True)

    def _install_mock_shim(self, target: Path) -> None:
        target.parent.mkdir(parents=True, exist_ok=True)
        shim = (
            "#!/bin/sh\n"
            f"exec {shlex.quote(sys.executable)} -B {shlex.quote(str(self.mock_script))} \"$@\"\n"
        )
        target.write_text(shim, encoding="utf-8")
        target.chmod(target.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)

    def _make_env(self, *, with_mock: bool = True, extra=None) -> dict:
        env = {
            "PATH": self.mock_path if with_mock else self.base_path,
            "HOME": str(self.home_dir),
            "MOCK_STATE_DIR": str(self.state_dir),
            "MOCK_HELP_TEXT": DEFAULT_HELP_TEXT,
            "MOCK_HELP_RC": "0",
        }
        if extra:
            for k, v in extra.items():
                if v is None:
                    env.pop(k, None)
                else:
                    env[k] = v
        return env

    def _run(
        self,
        args,
        *,
        stdin_text="hello prompt",
        env=None,
        cwd=None,
        direct=False,
    ):
        cmd = [str(WORKER), *args] if direct else [sys.executable, "-B", str(WORKER), *args]
        run_env = self._make_env() if env is None else env
        return subprocess.run(
            cmd,
            input=stdin_text,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            cwd=str(cwd) if cwd is not None else str(self.tmp),
            env=run_env,
            timeout=15,
        )

    def _last_call(self) -> dict:
        return json.loads((self.state_dir / "last_call.json").read_text(encoding="utf-8"))

    def _help_count(self) -> int:
        path = self.state_dir / "help_count.txt"
        if not path.is_file():
            return 0
        return len(path.read_text(encoding="utf-8").splitlines())

    def test_script_metadata_python39_syntax_and_direct_exec(self) -> None:
        self.assertTrue(WORKER.is_file())
        self.assertTrue(os.access(str(WORKER), os.X_OK), "claude_worker.py must be executable")
        src = WORKER.read_text(encoding="utf-8")
        self.assertEqual(src.splitlines()[0], "#!/usr/bin/env python3")
        ast.parse(src, filename=str(WORKER), feature_version=(3, 9))
        compile(src, str(WORKER), "exec")

        proc = self._run(["--help"], stdin_text="", direct=True)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("--strip-api-key", proc.stdout)
        self.assertIn("--timeout", proc.stdout)
        self.assertIn("Exit codes:", proc.stdout)

    def test_public_hygiene_no_private_leaks(self) -> None:
        banned = ["/Users/", "~/.gemini", "Beat 2", "tenn-dev", "BypassSandbox"]
        files = [
            p
            for p in sorted(SKILL_DIR.rglob("*"))
            if p.is_file()
            and not p.name.startswith(".")
            and "__pycache__" not in p.parts
        ]
        self.assertGreaterEqual(len(files), 3)
        for path in files:
            content = path.read_text(encoding="utf-8")
            for token in banned:
                self.assertNotIn(
                    token,
                    content,
                    f"Banned private token {token!r} found in {path.relative_to(SKILL_DIR)}",
                )

    def test_cli_validation_errors(self) -> None:
        bad_cases = [
            ["--stateless", "--resume", "sess-1"],
            ["--mode", "readonly", "--allow", "Bash(pytest *)"],
            ["--cwd", ""],
            ["--cwd", "   "],
            ["--cwd", str(self.tmp / "does-not-exist")],
            ["--prompt-file", ""],
            ["--prompt-file", "   "],
            ["--model", ""],
            ["--model", "bad model"],
            ["--model=-opus"],
            ["--model", "opus\nnext"],
            ["--model", "opus\x07bell"],
            ["--resume", ""],
            ["--resume=-bad"],
            ["--resume", "sess 1"],
            ["--resume", "sess\x01id"],
            ["--timeout", "0"],
            ["--timeout", "-1"],
            ["--timeout", "nan"],
            ["--timeout", "inf"],
            ["--timeout", "-inf"],
            ["--mode", "edit", "--allow", ""],
            ["--mode", "edit", "--allow", "   "],
            ["--mode", "edit", "--allow", "Bash"],
            ["--mode", "edit", "--allow", "Bash()"],
            ["--mode", "edit", "--allow", "Bash( )"],
            ["--mode", "edit", "--allow", "Bash(*)"],
            ["--mode", "edit", "--allow", "Bash( * )"],
            ["--mode", "edit", "--allow", "Bash(**)"],
            ["--mode", "edit", "--allow", "Bash(* *)"],
            ["--mode", "edit", "--allow", "Bash(:*)"],
            ["--mode", "edit", "--allow", "Bash(*:*)"],
            ["--mode", "edit", "--allow", "Bash(* foo)"],
            ["--mode", "edit", "--allow", "Bash(:foo)"],
            ["--mode", "edit", "--allow", "Tool()"],
            ["--mode", "edit", "--allow", "Tool(*)"],
            ["--mode", "edit", "--allow", "*"],
            ["--mode", "edit", "--allow", "Bash(pytest *),Bash(rm *)"],
            ["--mode", "edit", "--allow", "Bash(pytest *) Bash"],
            ["--mode", "edit", "--allow", "Bash(pytest *)\nBash(rm *)"],
            ["--mode", "edit", "--allow=--flag"],
        ]
        for argv in bad_cases:
            with self.subTest(argv=argv):
                proc = self._run(argv)
                self.assertEqual(proc.returncode, 2, f"Expected exit 2 for {argv}, got {proc.returncode}: {proc.stderr}")
                self.assertEqual(proc.stdout, "")

    def test_readonly_flags_default_model_omitted_and_no_help_probe(self) -> None:
        proc = self._run(["--mode", "readonly"])
        self.assertEqual(proc.returncode, 0, proc.stderr)
        out = json.loads(proc.stdout)
        self.assertEqual(out["session_id"], "sess-default")
        self.assertEqual(out["result"], "ok")
        self.assertEqual(out["model"], "claude-opus-4-6")
        self.assertFalse(out["is_error"])

        call = self._last_call()
        argv = call["argv"]
        self.assertEqual(argv[:3], ["-p", "--output-format", "json"])
        self.assertNotIn("--model", argv)
        self.assertNotIn("--bare", argv)
        self.assertNotIn("bypassPermissions", argv)
        self.assertNotIn("--dangerously-skip-permissions", argv)
        self.assertNotIn("--permission-prompts", argv)
        self.assertEqual(argv[argv.index("--permission-mode") + 1], "dontAsk")
        self.assertEqual(argv[argv.index("--tools") + 1], "Read,Glob,Grep,Bash")
        self.assertEqual(
            argv[argv.index("--allowedTools") + 1],
            "Read,Glob,Grep,Bash(git status *),Bash(git diff *),Bash(git log *),Bash(git show *)",
        )
        self.assertEqual(self._help_count(), 0)

    def test_edit_mode_flags_allow_dedupe_and_single_help_probe(self) -> None:
        proc = self._run(
            [
                "--mode",
                "edit",
                "--effort",
                "high",
                "--allow",
                " Bash(pytest *) ",
                "--allow",
                "Bash(pytest *)",
                "--allow",
                "Bash(uv run *)",
                "--allow",
                "mcp__github__list_prs",
            ]
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        call = self._last_call()
        argv = call["argv"]
        self.assertEqual(argv[argv.index("--permission-mode") + 1], "acceptEdits")
        self.assertEqual(argv[argv.index("--tools") + 1], "Read,Glob,Grep,Edit,Write,Bash")
        self.assertEqual(
            argv[argv.index("--allowedTools") + 1],
            "Read,Glob,Grep,Edit,Write,Bash(pytest *),Bash(uv run *),mcp__github__list_prs",
        )
        self.assertEqual(argv[argv.index("--effort") + 1], "high")
        self.assertEqual(argv[argv.index("--permission-prompts") + 1], "none")
        self.assertNotIn("--bare", argv)
        self.assertNotIn("bypassPermissions", argv)
        self.assertNotIn("--dangerously-skip-permissions", argv)
        self.assertEqual(self._help_count(), 1)

    def test_help_probe_boundary_and_failure_handling(self) -> None:
        # Substring lookalike and prose mentions must NOT match anchored option defs.
        env = self._make_env(
            extra={
                "MOCK_HELP_TEXT": (
                    "Usage: claude [options]\n"
                    "  --effort-level <n>   Not --effort\n"
                    "  Note: mentions --effort and --permission-prompts in prose.\n"
                )
            }
        )
        proc = self._run(["--mode", "edit", "--effort", "high"], env=env)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        argv = self._last_call()["argv"]
        self.assertNotIn("--effort", argv)
        self.assertNotIn("--permission-prompts", argv)
        self.assertIn("does not support --effort", proc.stderr)
        self.assertEqual(self._help_count(), 1)

        # Failed --help probe warns once, skips optional flags, and still succeeds.
        (self.state_dir / "help_count.txt").unlink()
        env_fail = self._make_env(extra={"MOCK_HELP_RC": "1"})
        proc2 = self._run(["--mode", "edit", "--effort", "high"], env=env_fail)
        self.assertEqual(proc2.returncode, 0, proc2.stderr)
        argv2 = self._last_call()["argv"]
        self.assertNotIn("--effort", argv2)
        self.assertNotIn("--permission-prompts", argv2)
        self.assertIn("--help' exited 1", proc2.stderr)
        self.assertEqual(self._help_count(), 1)

    def test_full_model_ids_and_aliases(self) -> None:
        models = [
            "opus",
            "sonnet",
            "haiku",
            "claude-sonnet-4-5",
            "arn:aws:bedrock:us-east-1:123:inference-profile/us.anthropic.claude-sonnet-4-5:0",
            "claude-opus-4-6@20260101",
            "opus[1m]",
        ]
        for model in models:
            with self.subTest(model=model):
                proc = self._run(["--model", model])
                self.assertEqual(proc.returncode, 0, proc.stderr)
                argv = self._last_call()["argv"]
                self.assertEqual(argv[argv.index("--model") + 1], model)

    def test_resume_repasses_permissions_and_stateless(self) -> None:
        proc_s = self._run(["--stateless"])
        self.assertEqual(proc_s.returncode, 0, proc_s.stderr)
        self.assertIn("--no-session-persistence", self._last_call()["argv"])

        proc_ro = self._run(["--mode", "readonly", "--resume", "sess-ro-1"])
        self.assertEqual(proc_ro.returncode, 0, proc_ro.stderr)
        argv_ro = self._last_call()["argv"]
        self.assertEqual(argv_ro[argv_ro.index("--resume") + 1], "sess-ro-1")
        self.assertEqual(argv_ro[argv_ro.index("--permission-mode") + 1], "dontAsk")
        self.assertIn("--tools", argv_ro)
        self.assertIn("--allowedTools", argv_ro)
        self.assertNotIn("--bare", argv_ro)
        self.assertNotIn("bypassPermissions", argv_ro)

        proc_ed = self._run(
            ["--mode", "edit", "--resume", "sess-ed-1", "--allow", "Bash(pytest *)"]
        )
        self.assertEqual(proc_ed.returncode, 0, proc_ed.stderr)
        argv_ed = self._last_call()["argv"]
        self.assertEqual(argv_ed[argv_ed.index("--resume") + 1], "sess-ed-1")
        self.assertEqual(argv_ed[argv_ed.index("--permission-mode") + 1], "acceptEdits")
        self.assertEqual(argv_ed[argv_ed.index("--permission-prompts") + 1], "none")
        self.assertIn("Bash(pytest *)", argv_ed[argv_ed.index("--allowedTools") + 1])
        self.assertNotIn("--bare", argv_ed)
        self.assertNotIn("bypassPermissions", argv_ed)

    def test_auth_passthrough_default_vs_strip_api_key(self) -> None:
        sentinels = {
            "ANTHROPIC_API_KEY": "sk-test-123",
            "ANTHROPIC_AUTH_TOKEN": "tok-456",
            "ANTHROPIC_BASE_URL": "https://example.invalid",
            "CLAUDE_CODE_USE_BEDROCK": "1",
            "CLAUDE_CODE_USE_VERTEX": "1",
        }

        # Default: every env var passes through untouched.
        proc_def = self._run(["--mode", "edit"], env=self._make_env(extra=sentinels))
        self.assertEqual(proc_def.returncode, 0, proc_def.stderr)
        seen_def = self._last_call()["env"]
        for k, v in sentinels.items():
            self.assertEqual(seen_def.get(k), v)

        # Opt-in --strip-api-key: removes ONLY ANTHROPIC_API_KEY (including on --help).
        proc_strip = self._run(
            ["--mode", "edit", "--strip-api-key"],
            env=self._make_env(extra=sentinels),
        )
        self.assertEqual(proc_strip.returncode, 0, proc_strip.stderr)
        seen_strip = self._last_call()["env"]
        help_env = json.loads((self.state_dir / "help_env.json").read_text(encoding="utf-8"))
        self.assertNotIn("ANTHROPIC_API_KEY", seen_strip)
        self.assertNotIn("ANTHROPIC_API_KEY", help_env)
        for k, v in sentinels.items():
            if k != "ANTHROPIC_API_KEY":
                self.assertEqual(seen_strip.get(k), v)

    def test_prompt_delivery_stdin_prompt_file_empty_and_cwd(self) -> None:
        multiline = "Line 1 'single' \"double\"\nLine 2 café — ✓\n"
        proc = self._run(["--cwd", str(self.work_dir)], stdin_text=multiline)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        call = self._last_call()
        self.assertEqual(call["stdin"], multiline)
        self.assertEqual(call["cwd"], os.path.realpath(str(self.work_dir)))

        # --prompt-file resolves relative to caller CWD, not --cwd.
        caller_dir = self.tmp / "caller"
        caller_dir.mkdir()
        (caller_dir / "prompt.txt").write_text("from relative file\n", encoding="utf-8")
        proc_pf = self._run(
            ["--cwd", str(self.work_dir), "--prompt-file", "prompt.txt"],
            stdin_text="",
            cwd=caller_dir,
        )
        self.assertEqual(proc_pf.returncode, 0, proc_pf.stderr)
        self.assertEqual(self._last_call()["stdin"], "from relative file\n")
        self.assertEqual(self._last_call()["cwd"], os.path.realpath(str(self.work_dir)))

        # Empty stdin, empty prompt file, and missing prompt file exit 2.
        proc_empty = self._run([], stdin_text="   \n\t ")
        self.assertEqual(proc_empty.returncode, 2)
        self.assertIn("Prompt is empty", proc_empty.stderr)

        empty_pf = self.tmp / "empty.txt"
        empty_pf.write_text("  \n", encoding="utf-8")
        proc_empty_pf = self._run(["--prompt-file", str(empty_pf)], stdin_text="")
        self.assertEqual(proc_empty_pf.returncode, 2)

        proc_missing_pf = self._run(
            ["--prompt-file", str(self.tmp / "missing.txt")], stdin_text=""
        )
        self.assertEqual(proc_missing_pf.returncode, 2)

    def test_json_parsing_noisy_output_errors_and_signals(self) -> None:
        # Noisy stdout with a decoy JSON line after a real type=="result" envelope.
        noisy_stdout = (
            "debug banner line\n"
            + json.dumps(
                {
                    "type": "result",
                    "session_id": "real-sess",
                    "result": "real answer",
                    "is_error": False,
                    "modelUsage": {"claude-sonnet-4-5": {"outputTokens": 15}},
                }
            )
            + "\n"
            + json.dumps({"session_id": "decoy", "result": "decoy"})
            + "\ntrailing warning\n"
        )
        proc = self._run(
            [],
            env=self._make_env(
                extra={"MOCK_STDOUT": noisy_stdout, "MOCK_STDERR": "harmless stderr\n"}
            ),
        )
        self.assertEqual(proc.returncode, 0)
        out = json.loads(proc.stdout)
        self.assertEqual(out["session_id"], "real-sess")
        self.assertEqual(out["result"], "real answer")
        self.assertEqual(out["model"], "claude-sonnet-4-5")

        # Non-zero exit with parseable JSON still prints compact JSON and propagates rc.
        proc_rc = self._run(
            [],
            env=self._make_env(
                extra={"MOCK_RC": "7", "MOCK_STDERR": "cli boom\n"}
            ),
        )
        self.assertEqual(proc_rc.returncode, 7)
        self.assertEqual(json.loads(proc_rc.stdout)["session_id"], "sess-default")
        self.assertIn("cli boom", proc_rc.stderr)

        # Exit 0 with is_error=true and errors list (result null) -> formats errors & exits 1.
        err_payload = json.dumps(
            {
                "type": "result",
                "session_id": "err-sess",
                "result": None,
                "is_error": True,
                "errors": ["rate limited", {"code": 429}],
            }
        )
        proc_err = self._run([], env=self._make_env(extra={"MOCK_STDOUT": err_payload}))
        self.assertEqual(proc_err.returncode, 1)
        out_err = json.loads(proc_err.stdout)
        self.assertTrue(out_err["is_error"])
        self.assertIn("rate limited", out_err["result"])
        self.assertIn("429", proc_err.stderr)

        # Subtype starting with "error" triggers is_error=true even if is_error is false.
        sub_payload = json.dumps(
            {
                "type": "result",
                "subtype": "error_max_turns",
                "session_id": "sub-sess",
                "result": "hit max turns",
                "is_error": False,
            }
        )
        proc_sub = self._run([], env=self._make_env(extra={"MOCK_STDOUT": sub_payload}))
        self.assertEqual(proc_sub.returncode, 1)
        self.assertTrue(json.loads(proc_sub.stdout)["is_error"])

        # Unparseable stdout forwards stderr + stdout to stderr and exits non-zero.
        proc_bad = self._run(
            [],
            env=self._make_env(
                extra={"MOCK_STDOUT": "not json at all", "MOCK_STDERR": "err detail"}
            ),
        )
        self.assertEqual(proc_bad.returncode, 1)
        self.assertEqual(proc_bad.stdout, "")
        self.assertIn("err detail", proc_bad.stderr)
        self.assertIn("not json at all", proc_bad.stderr)

        # Non-envelope JSON dict (e.g. {}) fails closed rather than exiting 0.
        proc_dict = self._run([], env=self._make_env(extra={"MOCK_STDOUT": "{}"}))
        self.assertEqual(proc_dict.returncode, 1)
        self.assertEqual(proc_dict.stdout, "")
        self.assertIn("{}", proc_dict.stderr)

        # Empty stdout + empty stderr emits a diagnostic rather than failing silently.
        proc_empty_out = self._run(
            [], env=self._make_env(extra={"MOCK_STDOUT": "", "MOCK_STDERR": ""})
        )
        self.assertEqual(proc_empty_out.returncode, 1)
        self.assertEqual(proc_empty_out.stdout, "")
        self.assertIn("empty output", proc_empty_out.stderr)

        # Signal death maps to 128 + signal.
        proc_sig = self._run(
            [], env=self._make_env(extra={"MOCK_KILL_SIG": str(int(signal.SIGKILL))})
        )
        self.assertEqual(proc_sig.returncode, 128 + int(signal.SIGKILL))

    def test_resolve_model_priority(self) -> None:
        # When --model is omitted, pick highest outputTokens (not first key).
        multi_usage = json.dumps(
            {
                "type": "result",
                "session_id": "m1",
                "result": "ok",
                "is_error": False,
                "modelUsage": {
                    "claude-haiku-4-5": {"outputTokens": 12},
                    "claude-opus-4-6": {"outputTokens": 900},
                },
            }
        )
        proc1 = self._run([], env=self._make_env(extra={"MOCK_STDOUT": multi_usage}))
        self.assertEqual(proc1.returncode, 0)
        self.assertEqual(json.loads(proc1.stdout)["model"], "claude-opus-4-6")

        # Explicit --model prefers substring match over higher token helper.
        proc2 = self._run(
            ["--model", "haiku"], env=self._make_env(extra={"MOCK_STDOUT": multi_usage})
        )
        self.assertEqual(proc2.returncode, 0)
        self.assertEqual(json.loads(proc2.stdout)["model"], "claude-haiku-4-5")

        # Fallback to payload["model"] and then requested model.
        explicit_only = json.dumps(
            {"type": "result", "session_id": "m2", "result": "ok", "model": "claude-custom"}
        )
        proc3 = self._run([], env=self._make_env(extra={"MOCK_STDOUT": explicit_only}))
        self.assertEqual(json.loads(proc3.stdout)["model"], "claude-custom")

        no_model = json.dumps({"type": "result", "session_id": "m3", "result": "ok"})
        proc4 = self._run(
            ["--model", "sonnet"], env=self._make_env(extra={"MOCK_STDOUT": no_model})
        )
        self.assertEqual(json.loads(proc4.stdout)["model"], "sonnet")

    def test_timeout_kills_process_group_including_sigterm_ignoring_grandchild(self) -> None:
        started = self.tmp / "timeout-started.txt"
        marker = self.tmp / "orphan-marker.txt"
        env = self._make_env(
            extra={
                "MOCK_SLEEP": "10",
                "MOCK_SPAWN_STARTED": str(started),
                "MOCK_SPAWN_MARKER": str(marker),
                "MOCK_SPAWN_DELAY": "1.2",
                "MOCK_SPAWN_IGNORE_SIGTERM": "1",
            }
        )
        proc = self._run(["--mode", "readonly", "--timeout", "1.0"], env=env)
        self.assertEqual(proc.returncode, 124)
        self.assertEqual(proc.stdout, "")
        self.assertIn("timed out", proc.stderr)
        self.assertTrue(
            started.exists(),
            "Grandchild did not start before timeout (non-vacuous check)",
        )
        time.sleep(1.0)
        self.assertFalse(
            marker.exists(),
            "SIGTERM-ignoring grandchild survived --timeout and wrote orphan marker",
        )

    def test_sigterm_to_worker_kills_process_group(self) -> None:
        started = self.tmp / "sigterm-started.txt"
        marker = self.tmp / "sigterm-orphan.txt"
        prompt_file = self.tmp / "sigterm-prompt.txt"
        prompt_file.write_text("hello prompt\n", encoding="utf-8")
        env = self._make_env(
            extra={
                "MOCK_SLEEP": "10",
                "MOCK_SPAWN_STARTED": str(started),
                "MOCK_SPAWN_MARKER": str(marker),
                "MOCK_SPAWN_DELAY": "1.2",
                "MOCK_SPAWN_IGNORE_SIGTERM": "1",
            }
        )
        with subprocess.Popen(
            [
                sys.executable,
                "-B",
                str(WORKER),
                "--mode",
                "readonly",
                "--prompt-file",
                str(prompt_file),
            ],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            cwd=str(self.tmp),
            env=env,
        ) as proc:
            try:
                deadline = time.monotonic() + 5.0
                while not started.exists() and time.monotonic() < deadline:
                    time.sleep(0.05)
                self.assertTrue(started.exists(), "Grandchild failed to start before SIGTERM")
                proc.send_signal(signal.SIGTERM)
                stdout, stderr = proc.communicate(timeout=10)
            except BaseException:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait(timeout=5)
                raise
        self.assertEqual(proc.returncode, 128 + int(signal.SIGTERM))
        self.assertEqual(stdout, b"")
        self.assertIn("terminated by signal", stderr.decode("utf-8", errors="replace"))
        time.sleep(1.3)
        self.assertFalse(
            marker.exists(),
            "Grandchild survived SIGTERM to worker and wrote orphan marker",
        )

    def test_hostile_ascii_locale_utf8_roundtrip(self) -> None:
        ascii_env_base = {
            "LC_ALL": "C",
            "PYTHONCOERCECLOCALE": "0",
            "PYTHONUTF8": "0",
            "PYTHONIOENCODING": "ascii",
        }
        utf8_prompt = "Prompt: café — “smart quotes” ✓\n"
        utf8_reply = json.dumps(
            {
                "type": "result",
                "session_id": "utf8-ok",
                "result": "Reply: naïve — “ok” 🚀",
                "is_error": False,
            },
            ensure_ascii=False,
        )
        utf8_stdout_file = self.tmp / "utf8_stdout.json"
        utf8_stdout_file.write_text(utf8_reply, encoding="utf-8")
        env_ok = self._make_env(
            extra={**ascii_env_base, "MOCK_STDOUT_FILE": str(utf8_stdout_file)}
        )
        proc = subprocess.run(
            [sys.executable, "-B", str(WORKER)],
            input=utf8_prompt.encode("utf-8"),
            capture_output=True,
            cwd=str(self.tmp),
            env=env_ok,
            timeout=15,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr.decode("utf-8", errors="replace"))
        parsed = json.loads(proc.stdout.decode("utf-8"))
        self.assertEqual(parsed["result"], "Reply: naïve — “ok” 🚀")
        self.assertEqual(self._last_call()["stdin"], utf8_prompt)

        # Non-ASCII stderr on error must also not raise UnicodeEncodeError.
        utf8_stderr_file = self.tmp / "utf8_stderr.txt"
        utf8_stderr_file.write_text("fatal — “boom” ✗\n", encoding="utf-8")
        env_err = self._make_env(
            extra={
                **ascii_env_base,
                "MOCK_RC": "1",
                "MOCK_STDOUT": "",
                "MOCK_STDERR_FILE": str(utf8_stderr_file),
            }
        )
        proc_err = subprocess.run(
            [sys.executable, "-B", str(WORKER)],
            input=b"hi",
            capture_output=True,
            cwd=str(self.tmp),
            env=env_err,
            timeout=15,
        )
        self.assertEqual(proc_err.returncode, 1)
        self.assertIn("fatal — “boom” ✗", proc_err.stderr.decode("utf-8"))

    def test_binary_discovery_fallback_relative_path_and_missing(self) -> None:
        # 1. Missing from both PATH and HOME/.local/bin -> exit 2.
        proc_missing = self._run([], env=self._make_env(with_mock=False))
        self.assertEqual(proc_missing.returncode, 2)
        self.assertIn("Could not find 'claude'", proc_missing.stderr)

        # 2. Fallback to ~/.local/bin/claude when absent from PATH.
        fallback_bin = self.home_dir / ".local" / "bin" / "claude"
        self._install_mock_shim(fallback_bin)
        proc_fb = self._run([], env=self._make_env(with_mock=False))
        self.assertEqual(proc_fb.returncode, 0, proc_fb.stderr)
        self.assertEqual(json.loads(proc_fb.stdout)["result"], "ok")
        fallback_bin.unlink()

        # 3. Relative PATH entry resolved to absolute path before changing --cwd.
        rel_bin_parent = self.tmp / "rel-caller"
        rel_bin = rel_bin_parent / "bin"
        self._install_mock_shim(rel_bin / "claude")
        env_rel = self._make_env(
            with_mock=False, extra={"PATH": f"./bin:{self.base_path}"}
        )
        proc_rel = self._run(
            ["--cwd", str(self.work_dir)],
            env=env_rel,
            cwd=rel_bin_parent,
        )
        self.assertEqual(proc_rel.returncode, 0, proc_rel.stderr)
        self.assertEqual(self._last_call()["cwd"], os.path.realpath(str(self.work_dir)))


if __name__ == "__main__":
    unittest.main(argv=[sys.argv[0]], verbosity=2)
PY
