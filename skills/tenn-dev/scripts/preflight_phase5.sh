#!/usr/bin/env bash
# Read-only Phase 5 preflight helper for the tenn-dev skill.
# Inspects git diff scope, CodeRabbit CLI availability/auth, and local scanners.
# Compatible with macOS Bash 3.2+ and Linux Bash.

set -euo pipefail

usage() {
  cat <<'EOF'
Usage: preflight_phase5.sh [--repo <path>] [--base <branch>] [--help]

Read-only environment probe for tenn-dev Phase 5 (Pre-PR Agentic Review Loop).
Outputs JSON describing git diff scope, CodeRabbit CLI readiness, available
local scanners, and the recommended Phase 5a engine.

Options:
  --repo <path>    Git repository path to inspect (default: current directory)
  --base <branch>  Explicit comparison base branch (default: auto-detected)
  -h, --help       Show this help message and exit

Exit Codes:
  0  Success; valid JSON emitted on stdout
  1  Precondition or environment error (missing dir, non-git repo, --base ref not found or no common ancestor)
  2  CLI usage error (unknown flag, missing/empty option value, or dash-prefixed --base)
EOF
}

REPO="."
BASE_OVERRIDE=""

while [ $# -gt 0 ]; do
  case "$1" in
    --repo)
      if [ $# -lt 2 ] || [ -z "$2" ]; then
        echo "Error: --repo requires a path argument" >&2
        exit 2
      fi
      REPO="$2"
      shift 2
      ;;
    --base)
      if [ $# -lt 2 ] || [ -z "$2" ]; then
        echo "Error: --base requires a branch argument" >&2
        exit 2
      fi
      case "$2" in
        -*)
          echo "Error: --base must not start with '-': $2" >&2
          exit 2
          ;;
      esac
      BASE_OVERRIDE="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Error: unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [ ! -d "$REPO" ]; then
  echo "Error: repo directory does not exist: $REPO" >&2
  exit 1
fi

# 1. Git repository inspection (strictly read-only; fail fast if not a git work tree)
if ! REPO_ROOT="$(git -C "$REPO" rev-parse --show-toplevel 2>/dev/null)"; then
  echo "Error: not a git repository: $REPO" >&2
  exit 1
fi

CURRENT_BRANCH="$(git -C "$REPO_ROOT" symbolic-ref --short HEAD 2>/dev/null || echo "HEAD")"
BASE_BRANCH=""
BASE_REF=""
COMMITTED_COUNT=0
STAGED_COUNT=0
UNSTAGED_COUNT=0
UNTRACKED_COUNT=0
HAS_CHANGES="false"

resolve_commit_ref() {
  git -C "$REPO_ROOT" rev-parse --verify --quiet "${1}^{commit}" >/dev/null 2>&1
}

if [ -n "$BASE_OVERRIDE" ]; then
  BASE_BRANCH="$BASE_OVERRIDE"
else
  # Try remote HEAD first (if it resolves to a commit), then local defaults, then origin defaults
  REMOTE_HEAD="$(git -C "$REPO_ROOT" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null || true)"
  if [ -n "$REMOTE_HEAD" ] && { resolve_commit_ref "${REMOTE_HEAD#origin/}" || resolve_commit_ref "$REMOTE_HEAD"; }; then
    BASE_BRANCH="${REMOTE_HEAD#origin/}"
  else
    for prefix in refs/heads refs/remotes/origin; do
      for candidate in main master develop; do
        if git -C "$REPO_ROOT" show-ref --verify --quiet "${prefix}/${candidate}" 2>/dev/null; then
          BASE_BRANCH="$candidate"
          break 2
        fi
      done
    done
  fi
fi

if [ -n "$BASE_BRANCH" ]; then
  if resolve_commit_ref "$BASE_BRANCH"; then
    BASE_REF="$BASE_BRANCH"
  elif resolve_commit_ref "origin/${BASE_BRANCH}"; then
    BASE_REF="origin/${BASE_BRANCH}"
  elif [ -n "$BASE_OVERRIDE" ]; then
    echo "Error: base branch ref not found: $BASE_OVERRIDE" >&2
    exit 1
  fi
fi

if resolve_commit_ref HEAD; then
  if [ -n "$BASE_REF" ]; then
    MERGE_BASE="$(git -C "$REPO_ROOT" merge-base "$BASE_REF" HEAD 2>/dev/null || true)"
    if [ -n "$MERGE_BASE" ]; then
      COMMITTED_COUNT="$({ git -C "$REPO_ROOT" diff -z --name-only "$MERGE_BASE" HEAD 2>/dev/null || true; } | LC_ALL=C tr -cd '\0' | wc -c | tr -d ' ')"
    elif [ -n "$BASE_OVERRIDE" ]; then
      echo "Error: no common ancestor between base '$BASE_OVERRIDE' and HEAD" >&2
      exit 1
    else
      echo "Warning: no common ancestor between auto-detected base '$BASE_BRANCH' and HEAD; committed_files_count set to 0" >&2
    fi
  else
    echo "Warning: could not resolve a base branch; committed_files_count=0 is not authoritative; pass --base" >&2
  fi
fi

# Strictly read-only worktree/index counts (avoids rewriting .git/index stat cache)
while IFS= read -r -d '' entry; do
  xy="${entry:0:2}"
  x="${entry:0:1}"
  y="${entry:1:1}"
  if [ "$xy" = "??" ]; then
    UNTRACKED_COUNT=$((UNTRACKED_COUNT + 1))
  else
    if [ "$x" != " " ] && [ "$x" != "!" ]; then
      STAGED_COUNT=$((STAGED_COUNT + 1))
    fi
    if [ "$y" != " " ] && [ "$y" != "!" ]; then
      UNSTAGED_COUNT=$((UNSTAGED_COUNT + 1))
    fi
    if [ "$x" = "R" ] || [ "$x" = "C" ] || [ "$y" = "R" ] || [ "$y" = "C" ]; then
      IFS= read -r -d '' _ || true
    fi
  fi
done < <(git -C "$REPO_ROOT" --no-optional-locks status --porcelain=v1 -z -uall 2>/dev/null || echo "Warning: git status failed; worktree/index counts may be incomplete" >&2)

TOTAL_CHANGES=$((COMMITTED_COUNT + STAGED_COUNT + UNSTAGED_COUNT + UNTRACKED_COUNT))
if [ "$TOTAL_CHANGES" -gt 0 ]; then
  HAS_CHANGES="true"
fi

# 2. CodeRabbit CLI inspection (strictly read-only: never triggers login or review)
CR_AVAILABLE="false"
CR_PATH=""
CR_VERSION=""
CR_AUTHENTICATED="false"
CR_STATUS_NOTE="not_installed"

TIMEOUT_BIN=""
if command -v timeout >/dev/null 2>&1; then
  TIMEOUT_BIN="timeout"
elif command -v gtimeout >/dev/null 2>&1; then
  TIMEOUT_BIN="gtimeout"
fi

run_with_timeout() {
  if [ -n "$TIMEOUT_BIN" ]; then
    "$TIMEOUT_BIN" 10 "$@" </dev/null
  else
    "$@" </dev/null
  fi
}

if CR_PATH="$(command -v coderabbit 2>/dev/null)"; then
  CR_AVAILABLE="true"
  CR_VERSION="$({ run_with_timeout coderabbit --version 2>/dev/null || true; } | head -n 1)"

  AUTH_OUT="$(run_with_timeout coderabbit auth status --agent 2>/dev/null || true)"
  if printf '%s' "$AUTH_OUT" | grep -Eq '"authenticated"[[:space:]]*:[[:space:]]*true'; then
    CR_AUTHENTICATED="true"
    CR_STATUS_NOTE="authenticated"
  elif printf '%s' "$AUTH_OUT" | grep -Eq '"authenticated"[[:space:]]*:[[:space:]]*false'; then
    CR_STATUS_NOTE="unauthenticated"
  else
    CR_STATUS_NOTE="auth_check_unavailable"
  fi
fi

# 3. Local static analyzers / security scanners (read-only PATH probe)
SCANNERS=""
for tool in gitleaks semgrep bandit ruff eslint tsc golangci-lint shellcheck; do
  if command -v "$tool" >/dev/null 2>&1; then
    if [ -n "$SCANNERS" ]; then
      SCANNERS="${SCANNERS},${tool}"
    else
      SCANNERS="${tool}"
    fi
  fi
done

# 4. Recommendation
shell_quote() {
  case "$1" in
    ""|*[!A-Za-z0-9._/-]*)
      printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
      ;;
    *)
      printf '%s' "$1"
      ;;
  esac
}

RECOMMENDED_ENGINE="native_adversarial"
RECOMMENDED_CMD=""

if [ "$CR_AVAILABLE" = "true" ] && [ "$CR_AUTHENTICATED" = "true" ]; then
  RECOMMENDED_ENGINE="coderabbit"
  RECOMMENDED_CMD="coderabbit review --agent --gate major"
  if [ -n "$BASE_REF" ]; then
    RECOMMENDED_CMD="${RECOMMENDED_CMD} --base $(shell_quote "$BASE_REF")"
  fi
  if [ "$UNTRACKED_COUNT" -gt 0 ]; then
    RECOMMENDED_CMD="${RECOMMENDED_CMD} --include-untracked"
  fi
fi

# 5. Emit valid JSON (use working python3 when available, POSIX fallback otherwise)
if command -v python3 >/dev/null 2>&1 && python3 -c 'import json' >/dev/null 2>&1; then
  python3 - \
    "$REPO_ROOT" "$CURRENT_BRANCH" "$BASE_BRANCH" \
    "$COMMITTED_COUNT" "$STAGED_COUNT" "$UNSTAGED_COUNT" "$UNTRACKED_COUNT" "$HAS_CHANGES" \
    "$CR_AVAILABLE" "$CR_PATH" "$CR_VERSION" "$CR_AUTHENTICATED" "$CR_STATUS_NOTE" \
    "$SCANNERS" "$RECOMMENDED_ENGINE" "$RECOMMENDED_CMD" <<'PY'
import json
import sys

(
    repo_root, branch, base_branch,
    committed, staged, unstaged, untracked, has_changes,
    cr_avail, cr_path, cr_ver, cr_auth, cr_note,
    scanners, rec_engine, rec_cmd,
) = sys.argv[1:]

payload = {
    "git": {
        "is_repo": True,
        "repo_root": repo_root,
        "current_branch": branch,
        "base_branch": base_branch,
        "committed_files_count": int(committed),
        "staged_files_count": int(staged),
        "unstaged_files_count": int(unstaged),
        "untracked_files_count": int(untracked),
        "has_changes": has_changes == "true",
    },
    "coderabbit": {
        "available": cr_avail == "true",
        "path": cr_path,
        "version": cr_ver,
        "authenticated": cr_auth == "true",
        "status": cr_note,
    },
    "local_scanners": [s for s in scanners.split(",") if s],
    "recommendation": {
        "engine": rec_engine,
        "command": rec_cmd,
    },
}
print(json.dumps(payload, indent=2))
PY
else
  # Minimal POSIX fallback when python3 is absent or broken (e.g. macOS stub)
  json_escape() {
    printf '%sx' "$1" \
      | LC_ALL=C tr -d '\001-\010\013\014\016-\037' \
      | awk '
          function esc(s,    i, c, r) {
            r = ""
            for (i = 1; i <= length(s); i++) {
              c = substr(s, i, 1)
              if (c == "\\") r = r "\\\\"
              else if (c == "\"") r = r "\\\""
              else if (c == "\r") r = r "\\r"
              else if (c == "\t") r = r "\\t"
              else r = r c
            }
            return r
          }
          {
            line = esc($0)
            out = (NR == 1 ? line : out "\\n" line)
          }
          END {
            printf "%s", substr(out, 1, length(out) - 1)
          }
        '
  }
  SCANNERS_JSON=""
  if [ -n "$SCANNERS" ]; then
    SCANNERS_JSON="\"$(printf '%s' "$SCANNERS" | sed 's/,/", "/g')\""
  fi
  cat <<EOF
{
  "git": {
    "is_repo": true,
    "repo_root": "$(json_escape "$REPO_ROOT")",
    "current_branch": "$(json_escape "$CURRENT_BRANCH")",
    "base_branch": "$(json_escape "$BASE_BRANCH")",
    "committed_files_count": ${COMMITTED_COUNT},
    "staged_files_count": ${STAGED_COUNT},
    "unstaged_files_count": ${UNSTAGED_COUNT},
    "untracked_files_count": ${UNTRACKED_COUNT},
    "has_changes": ${HAS_CHANGES}
  },
  "coderabbit": {
    "available": ${CR_AVAILABLE},
    "path": "$(json_escape "$CR_PATH")",
    "version": "$(json_escape "$CR_VERSION")",
    "authenticated": ${CR_AUTHENTICATED},
    "status": "$(json_escape "$CR_STATUS_NOTE")"
  },
  "local_scanners": [${SCANNERS_JSON}],
  "recommendation": {
    "engine": "$(json_escape "$RECOMMENDED_ENGINE")",
    "command": "$(json_escape "$RECOMMENDED_CMD")"
  }
}
EOF
fi
