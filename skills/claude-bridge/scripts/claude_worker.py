#!/usr/bin/env python3
"""Headless bridge to the user's unmodified local Claude Code CLI."""

from __future__ import annotations

import argparse
import json
import math
import os
import re
import shutil
import signal
import subprocess
import sys
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

READONLY_TOOLS = "Read,Glob,Grep,Bash"
READONLY_ALLOWED_TOOLS = [
    "Read",
    "Glob",
    "Grep",
    "Bash(git status *)",
    "Bash(git diff *)",
    "Bash(git log *)",
    "Bash(git show *)",
]

EDIT_TOOLS = "Read,Glob,Grep,Edit,Write,Bash"
EDIT_BASE_ALLOWED_TOOLS = [
    "Read",
    "Glob",
    "Grep",
    "Edit",
    "Write",
]

# Reject top-level commas, whitespace outside parentheses, empty parens, and
# control chars because Claude Code splits --allowedTools on commas and spaces.
ALLOW_SPEC_RE = re.compile(r"^([A-Za-z_][\w.-]*)(?:\(([^(),\x00-\x1f\x7f]+)\))?$")
WILDCARD_ONLY_RE = re.compile(r"^[\s*:]+$")


class _SignalExit(BaseException):
    def __init__(self, signum: int) -> None:
        super().__init__(signum)
        self.signum = signum


def configure_stdio() -> None:
    for stream in (sys.stdin, sys.stdout, sys.stderr):
        if stream is not None and hasattr(stream, "reconfigure"):
            try:
                stream.reconfigure(encoding="utf-8", errors="replace")
            except (OSError, ValueError):
                pass


def is_valid_token(value: str) -> bool:
    if not value or value.startswith("-"):
        return False
    return not any(
        ch.isspace() or ord(ch) < 0x20 or ord(ch) == 0x7F for ch in value
    )


def is_valid_allow_spec(spec: str) -> bool:
    match = ALLOW_SPEC_RE.match(spec)
    if not match:
        return False
    tool, inner = match.group(1), match.group(2)
    if inner is not None and WILDCARD_ONLY_RE.match(inner):
        return False
    if tool == "Bash" and (
        inner is None or inner.lstrip().startswith(("*", ":"))
    ):
        return False
    return True


def find_claude_bin() -> str:
    found = shutil.which("claude")
    if found:
        return os.path.abspath(found)
    try:
        fallback = Path.home() / ".local" / "bin" / "claude"
        if fallback.is_file() and os.access(fallback, os.X_OK):
            return os.path.abspath(fallback)
    except RuntimeError:
        pass
    raise FileNotFoundError(
        "Could not find 'claude' on PATH or at ~/.local/bin/claude."
    )


def fetch_help_text(
    claude_bin: str,
    env: Dict[str, str],
    timeout: Optional[float],
) -> Optional[str]:
    probe_timeout = 15.0 if timeout is None else min(15.0, timeout)
    try:
        proc = subprocess.run(
            [claude_bin, "--help"],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            env=env,
            timeout=probe_timeout,
        )
    except (OSError, subprocess.SubprocessError) as exc:
        print(
            f"Warning: failed to probe '{claude_bin} --help' ({exc}); "
            "skipping optional CLI flags.",
            file=sys.stderr,
        )
        return None
    if proc.returncode != 0:
        print(
            f"Warning: '{claude_bin} --help' exited {proc.returncode}; "
            "skipping optional CLI flags.",
            file=sys.stderr,
        )
        return None
    return proc.stdout or ""


def help_has_flag(help_text: Optional[str], flag: str) -> bool:
    if not help_text:
        return False
    pattern = rf"(?m)^\s*(?:-\w,\s*)?{re.escape(flag)}(?![\w-])"
    return re.search(pattern, help_text) is not None


def read_prompt(prompt_file: Optional[str]) -> str:
    if prompt_file is not None:
        path = Path(prompt_file)
        if not path.is_file():
            raise FileNotFoundError(f"Prompt file not found: {prompt_file}")
        prompt = path.read_text(encoding="utf-8", errors="replace")
    else:
        if sys.stdin is None or sys.stdin.isatty():
            raise ValueError("Provide a prompt via stdin or --prompt-file.")
        prompt = sys.stdin.read()
    if not prompt.strip():
        raise ValueError("Prompt is empty.")
    return prompt


def is_claude_envelope(obj: Dict[str, Any]) -> bool:
    return (
        obj.get("type") == "result"
        or "session_id" in obj
        or "result" in obj
        or "is_error" in obj
    )


def parse_claude_json(stdout: str) -> Optional[Dict[str, Any]]:
    text = stdout.strip()
    if not text:
        return None
    try:
        parsed = json.loads(text)
        if isinstance(parsed, dict) and is_claude_envelope(parsed):
            return parsed
    except json.JSONDecodeError:
        pass

    # Fallback if non-JSON log lines leaked onto stdout:
    # prefer an explicit result envelope over looser matches.
    fallback: Optional[Dict[str, Any]] = None
    for line in reversed(text.splitlines()):
        candidate = line.strip()
        if not candidate.startswith("{"):
            continue
        try:
            parsed = json.loads(candidate)
        except json.JSONDecodeError:
            continue
        if not isinstance(parsed, dict):
            continue
        if parsed.get("type") == "result":
            return parsed
        if fallback is None and is_claude_envelope(parsed):
            fallback = parsed
    return fallback


def format_errors(errors: Any) -> str:
    if not errors:
        return ""
    if isinstance(errors, str):
        return errors.strip()
    if isinstance(errors, list):
        parts: List[str] = []
        for item in errors:
            if isinstance(item, str):
                if item.strip():
                    parts.append(item.strip())
            elif item is not None:
                parts.append(json.dumps(item, ensure_ascii=False))
        return "\n".join(parts)
    return json.dumps(errors, ensure_ascii=False)


def _output_tokens(item: Tuple[str, Any]) -> float:
    stats = item[1]
    if isinstance(stats, dict):
        val = stats.get("outputTokens")
        if (
            isinstance(val, (int, float))
            and not isinstance(val, bool)
            and math.isfinite(val)
            and val >= 0
        ):
            return float(val)
    return -1.0


def resolve_model(
    payload: Dict[str, Any],
    requested_model: Optional[str],
) -> Optional[str]:
    model_usage = payload.get("modelUsage")
    if isinstance(model_usage, dict) and model_usage:
        if requested_model:
            req_lower = requested_model.lower()
            for name in model_usage:
                if req_lower in name.lower():
                    return name
        return max(model_usage.items(), key=_output_tokens)[0]
    explicit = payload.get("model")
    if isinstance(explicit, str) and explicit:
        return explicit
    return requested_model


def build_command(
    claude_bin: str,
    args: argparse.Namespace,
    env: Dict[str, str],
) -> List[str]:
    # Never pass --bare so the user's configured claude CLI auth and settings
    # remain intact.
    cmd: List[str] = [
        claude_bin,
        "-p",
        "--output-format",
        "json",
    ]
    if args.model is not None:
        cmd.extend(["--model", args.model])

    help_text = (
        fetch_help_text(claude_bin, env, args.timeout)
        if (args.effort or args.mode == "edit")
        else None
    )

    if args.effort and help_text is not None:
        if help_has_flag(help_text, "--effort"):
            cmd.extend(["--effort", args.effort])
        else:
            print(
                "Warning: installed claude CLI does not support --effort; ignoring.",
                file=sys.stderr,
            )

    if args.stateless:
        cmd.append("--no-session-persistence")

    if args.resume is not None:
        cmd.extend(["--resume", args.resume])

    # Always pass explicit permission/tool flags (including on --resume,
    # since `claude -p --resume` does not restore prior permission flags).
    if args.mode == "readonly":
        cmd.extend(
            [
                "--permission-mode",
                "dontAsk",
                "--tools",
                READONLY_TOOLS,
                "--allowedTools",
                ",".join(READONLY_ALLOWED_TOOLS),
            ]
        )
    else:
        allowed = list(dict.fromkeys([*EDIT_BASE_ALLOWED_TOOLS, *args.allow]))
        cmd.extend(
            [
                "--permission-mode",
                "acceptEdits",
                "--tools",
                EDIT_TOOLS,
                "--allowedTools",
                ",".join(allowed),
            ]
        )
        if help_has_flag(help_text, "--permission-prompts"):
            cmd.extend(["--permission-prompts", "none"])

    return cmd


def terminate_process_group(proc: subprocess.Popen) -> None:
    pgid = proc.pid
    for sig, fallback_kill in (
        (signal.SIGTERM, proc.terminate),
        (signal.SIGKILL, proc.kill),
    ):
        try:
            os.killpg(pgid, sig)
        except ProcessLookupError:
            if proc.poll() is None:
                try:
                    proc.wait(timeout=2.0)
                except subprocess.TimeoutExpired:
                    pass
            return
        except OSError:
            if proc.poll() is None:
                fallback_kill()
        if proc.poll() is None:
            try:
                proc.wait(timeout=2.0)
            except subprocess.TimeoutExpired:
                pass


def run_claude(
    cmd: List[str],
    prompt: str,
    cwd: Optional[str],
    env: Dict[str, str],
    timeout: Optional[float],
) -> Tuple[int, str, str]:
    proc = subprocess.Popen(
        cmd,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        encoding="utf-8",
        errors="replace",
        cwd=cwd,
        env=env,
        start_new_session=True,
    )
    try:
        stdout, stderr = proc.communicate(input=prompt, timeout=timeout)
    except (subprocess.TimeoutExpired, KeyboardInterrupt, _SignalExit):
        terminate_process_group(proc)
        raise
    finally:
        for pipe in (proc.stdin, proc.stdout, proc.stderr):
            if pipe is not None:
                pipe.close()
    return proc.returncode, stdout or "", stderr or ""


def write_stderr_line(text: str) -> None:
    if not text:
        return
    sys.stderr.write(text)
    if not text.endswith("\n"):
        sys.stderr.write("\n")


def parse_args(argv: List[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description=(
            "Run headless Claude Code using the user's unmodified local claude "
            "CLI and configured authentication."
        ),
        epilog=(
            "Exit codes: 0=success, 1=CLI/JSON error, 2=usage/preflight error, "
            "124=timeout, 130=interrupted, 128+N=signal N, or claude's "
            "non-zero exit code."
        ),
    )
    parser.add_argument(
        "--model",
        default=None,
        metavar="MODEL",
        help=(
            "Optional model alias or full model ID accepted by 'claude --model'. "
            "Omit to use your local claude CLI default."
        ),
    )
    parser.add_argument(
        "--effort",
        choices=("low", "medium", "high", "xhigh", "max"),
        default=None,
        help="Optional reasoning effort level (passed when supported by claude CLI).",
    )
    parser.add_argument(
        "--mode",
        choices=("readonly", "edit"),
        default="readonly",
        help="Execution mode (default: readonly).",
    )
    parser.add_argument(
        "--allow",
        action="append",
        default=[],
        metavar="TOOL_SPEC",
        help=(
            "Additional --allowedTools rule for edit mode (repeatable, e.g. "
            "'Bash(pytest *)'). Rejects bare Bash, wildcard-only/empty "
            "patterns, commas, control chars, and whitespace outside parentheses."
        ),
    )
    parser.add_argument(
        "--cwd",
        default=None,
        help="Working directory for the claude subprocess.",
    )
    parser.add_argument(
        "--resume",
        default=None,
        metavar="SESSION_ID",
        help="Resume an existing Claude session by session_id.",
    )
    parser.add_argument(
        "--stateless",
        action="store_true",
        help="Disable session persistence (--no-session-persistence).",
    )
    parser.add_argument(
        "--prompt-file",
        default=None,
        metavar="PATH",
        help=(
            "Read prompt from file (resolved relative to caller CWD, not --cwd) "
            "instead of stdin."
        ),
    )
    parser.add_argument(
        "--strip-api-key",
        action="store_true",
        help=(
            "Opt-in: remove only ANTHROPIC_API_KEY from the subprocess "
            "environment so the local claude CLI uses its logged-in session."
        ),
    )
    parser.add_argument(
        "--timeout",
        type=float,
        default=None,
        metavar="SECONDS",
        help=(
            "Optional finite positive timeout in seconds for the claude "
            "invocation (terminates the subprocess group and exits 124)."
        ),
    )
    args = parser.parse_args(argv)

    for flag, val in (("--model", args.model), ("--resume", args.resume)):
        if val is not None and not is_valid_token(val):
            parser.error(
                f"{flag} must be non-empty, contain no whitespace or control "
                "characters, and not start with '-'."
            )
    if args.stateless and args.resume is not None:
        parser.error("--stateless and --resume cannot be combined.")
    if args.mode == "readonly" and args.allow:
        parser.error("--allow is only valid with --mode edit.")
    if args.cwd is not None:
        if not args.cwd.strip() or not Path(args.cwd).is_dir():
            parser.error(f"--cwd directory does not exist: {args.cwd!r}")
    if args.prompt_file is not None and not args.prompt_file.strip():
        parser.error("--prompt-file must not be empty.")
    if args.timeout is not None and (
        not math.isfinite(args.timeout) or args.timeout <= 0
    ):
        parser.error("--timeout must be a finite positive number.")

    cleaned_allow: List[str] = []
    for raw_spec in args.allow:
        spec = raw_spec.strip()
        if not is_valid_allow_spec(spec):
            parser.error(
                f"Invalid --allow rule {raw_spec!r}: must be a single scoped "
                "tool spec (no bare Bash, empty/wildcard-only patterns, "
                "commas, control chars, or whitespace outside parentheses)."
            )
        cleaned_allow.append(spec)
    args.allow = cleaned_allow

    return args


def _install_signal_handlers() -> None:
    def _on_signal(signum: int, _frame: Any) -> None:
        signal.signal(signum, signal.SIG_IGN)
        raise _SignalExit(signum)

    for sig_name in ("SIGTERM", "SIGHUP"):
        sig = getattr(signal, sig_name, None)
        if sig is not None:
            signal.signal(sig, _on_signal)


def main(argv: List[str]) -> int:
    configure_stdio()
    args = parse_args(argv)

    try:
        claude_bin = find_claude_bin()
        prompt = read_prompt(args.prompt_file)
    except (FileNotFoundError, ValueError, OSError) as exc:
        print(f"claude_worker.py error: {exc}", file=sys.stderr)
        return 2

    env = os.environ.copy()
    if args.strip_api_key:
        env.pop("ANTHROPIC_API_KEY", None)

    _install_signal_handlers()

    try:
        cmd = build_command(claude_bin, args, env)
        rc, stdout, stderr = run_claude(
            cmd=cmd,
            prompt=prompt,
            cwd=args.cwd,
            env=env,
            timeout=args.timeout,
        )
    except subprocess.TimeoutExpired:
        print(
            f"claude_worker.py error: claude CLI timed out after {args.timeout:g}s.",
            file=sys.stderr,
        )
        return 124
    except KeyboardInterrupt:
        print("claude_worker.py error: interrupted.", file=sys.stderr)
        return 130
    except _SignalExit as exc:
        print(
            f"claude_worker.py error: terminated by signal {exc.signum}.",
            file=sys.stderr,
        )
        return 128 + exc.signum
    except OSError as exc:
        print(f"Failed to execute claude CLI: {exc}", file=sys.stderr)
        return 1

    exit_code = 128 - rc if rc < 0 else rc
    payload = parse_claude_json(stdout)
    if payload is None:
        if stderr or stdout:
            write_stderr_line(stderr)
            write_stderr_line(stdout)
        else:
            write_stderr_line("claude_worker.py error: claude CLI returned empty output.")
        return exit_code if exit_code != 0 else 1

    subtype = payload.get("subtype")
    is_error = bool(payload.get("is_error", False)) or (
        isinstance(subtype, str) and subtype.startswith("error")
    )
    errors_text = format_errors(payload.get("errors"))
    result_val = payload.get("result")
    if not result_val and errors_text:
        result_val = errors_text

    compact = {
        "session_id": payload.get("session_id"),
        "result": result_val,
        "model": resolve_model(payload, args.model),
        "is_error": is_error,
    }
    print(json.dumps(compact, ensure_ascii=False))

    if exit_code != 0 or is_error:
        if stderr:
            write_stderr_line(stderr)
        elif compact["result"]:
            write_stderr_line(str(compact["result"]))
        return exit_code if exit_code != 0 else 1

    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
