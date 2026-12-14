#!/usr/bin/env bash
# Validation & unit-test suite for agent-skills / tenn-dev (Bash + Python 3 stdlib).
# Suite A: agentskills.io compliance validator for all skills/*/ (+ negative self-tests)
# Suite B: Hermetic unit tests for skills/tenn-dev/scripts/preflight_phase5.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)"
PREFLIGHT="$REPO_ROOT/skills/tenn-dev/scripts/preflight_phase5.sh"

REAL_BASH="${BASH:-$(command -v bash)}"
if ! command -v python3 >/dev/null 2>&1 || ! REAL_PYTHON3="$(python3 -c 'import json, sys; print(sys.executable)' 2>/dev/null)"; then
  echo "Error: working python3 with stdlib json is required to run tests/test_tenn_dev.sh" >&2
  exit 1
fi
GIT_EXEC_PATH="$(git --exec-path)"

PASS_COUNT=0
FAIL_COUNT=0

pass() {
  PASS_COUNT=$((PASS_COUNT + 1))
  printf '  [PASS] %s\n' "$1"
}

fail() {
  FAIL_COUNT=$((FAIL_COUNT + 1))
  printf '  [FAIL] %s\n' "$1" >&2
}

assert_eq() {
  local label="$1" expected="$2" actual="$3"
  if [ "$expected" = "$actual" ]; then
    pass "$label"
  else
    fail "$label (expected='$expected', actual='$actual')"
  fi
}

assert_contains() {
  local label="$1" needle="$2" haystack="$3"
  if printf '%s' "$haystack" | grep -Fq -- "$needle"; then
    pass "$label"
  else
    fail "$label (expected substring '$needle' in '$haystack')"
  fi
}

assert_json() {
  local label="$1" json_str="$2"
  shift 2
  local err
  if err="$("$REAL_PYTHON3" -c '
import json, sys
try:
    data = json.load(sys.stdin)
except Exception as exc:
    sys.stderr.write(f"invalid JSON: {exc}\n")
    sys.exit(1)
for spec in sys.argv[1:]:
    path, expected = spec.split("=", 1)
    cur = data
    for part in path.split("."):
        if not isinstance(cur, dict) or part not in cur:
            sys.stderr.write(f"missing key {path!r}\n")
            sys.exit(1)
        cur = cur[part]
    if isinstance(cur, bool):
        actual = "true" if cur else "false"
    elif isinstance(cur, list):
        actual = ",".join(str(x) for x in cur)
    else:
        actual = str(cur)
    if actual != expected:
        sys.stderr.write(f"{path}: expected={expected!r}, actual={actual!r}\n")
        sys.exit(1)
' "$@" <<<"$json_str" 2>&1)"; then
    pass "$label"
  else
    fail "$label ($err)"
  fi
}

# ==============================================================================
# Suite A: agentskills.io Compliance Validator (+ negative fixture self-tests)
# ==============================================================================
printf '=== Suite A: agentskills.io compliance validator ===\n'

SUITE_A_OK=1
if ! "$REAL_PYTHON3" - "$REPO_ROOT" <<'PY'
import json
import os
import re
import stat
import subprocess
import sys
import tempfile
from pathlib import Path

ALLOWED_KEYS = {"name", "description", "license", "compatibility", "metadata", "allowed-tools"}
EMAIL_RE = re.compile(r"\b[A-Za-z0-9._%+-]+@([A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+)\b")
ALLOWED_EMAIL_DOMAINS = {
    "example.com",
    "example.org",
    "example.net",
    "noreply.github.com",
    "users.noreply.github.com",
}
BANNED_CS_TOKENS = ("/Users/",)
NAME_RE = re.compile(r"^[a-z0-9]+(-[a-z0-9]+)*$")
LINK_RE = re.compile(r"(?<!!)\[[^\]]*\]\(([^)]+)\)")
FENCE_OPEN_RE = re.compile(r"^\s*(`{3,}|~{3,})")
HEADING_RE = re.compile(r"^(#{1,6})\s+(.+?)\s*#*\s*$")
INLINE_CODE_RE = re.compile(r"`[^`]*`")


def unquote(val: str) -> str:
    if len(val) >= 2 and val[0] == val[-1] and val[0] in ("'", '"'):
        return val[1:-1]
    return val


def iter_markdown_lines(text: str, skip_frontmatter: bool = False):
    lines = text.splitlines()
    start = 0
    if skip_frontmatter and lines and lines[0].strip() == "---":
        for idx in range(1, len(lines)):
            if lines[idx].strip() == "---":
                start = idx + 1
                break
    fence_char = ""
    fence_len = 0
    for lineno in range(start + 1, len(lines) + 1):
        line = lines[lineno - 1]
        if fence_char:
            stripped = line.strip()
            if stripped and set(stripped) == {fence_char} and len(stripped) >= fence_len:
                fence_char = ""
                fence_len = 0
            continue
        m = FENCE_OPEN_RE.match(line)
        if m:
            fence_char = m.group(1)[0]
            fence_len = len(m.group(1))
            continue
        yield lineno, line


def parse_frontmatter(text: str):
    lines = text.splitlines()
    if not lines or lines[0].strip() != "---":
        return None, ["SKILL.md must start with YAML frontmatter '---'"]
    end_idx = None
    for idx in range(1, len(lines)):
        if lines[idx].strip() == "---":
            end_idx = idx
            break
    if end_idx is None:
        return None, ["SKILL.md frontmatter missing closing '---'"]

    fm_lines = lines[1:end_idx]
    data = {}
    errors = []
    i = 0
    while i < len(fm_lines):
        raw = fm_lines[i]
        if not raw.strip() or raw.lstrip().startswith("#"):
            i += 1
            continue
        if raw[0].isspace():
            errors.append(f"unexpected indentation in frontmatter line {i + 2}")
            i += 1
            continue
        m = re.match(r"^([A-Za-z0-9_-]+):(?:\s*(.*))?$", raw)
        if not m:
            errors.append(f"malformed frontmatter line {i + 2}: {raw!r}")
            i += 1
            continue
        key, rest = m.group(1), (m.group(2) or "").strip()
        if key in data:
            errors.append(f"duplicate frontmatter key: {key}")
        if key not in ALLOWED_KEYS:
            errors.append(f"unexpected frontmatter key: {key}")

        if rest in (">", ">-", "|", "|-"):
            block = []
            i += 1
            while i < len(fm_lines) and (fm_lines[i].startswith(" ") or fm_lines[i].strip() == ""):
                block.append(fm_lines[i].strip())
                i += 1
            data[key] = " ".join(x for x in block if x) if rest.startswith(">") else "\n".join(block).strip()
            continue

        if key == "metadata" and rest == "":
            meta = {}
            meta_indent = None
            i += 1
            while i < len(fm_lines) and (fm_lines[i].startswith(" ") or fm_lines[i].strip() == ""):
                sub = fm_lines[i]
                if not sub.strip() or sub.lstrip().startswith("#"):
                    i += 1
                    continue
                indent = len(sub) - len(sub.lstrip(" "))
                if meta_indent is None:
                    meta_indent = indent
                if indent != meta_indent or sub.lstrip().startswith("- "):
                    errors.append(f"metadata must be a 1-level string map (line {i + 2})")
                    i += 1
                    continue
                sm = re.match(r"^\s+([A-Za-z0-9_.-]+):\s*(.+?)\s*$", sub)
                if not sm:
                    errors.append(f"malformed metadata entry on line {i + 2}")
                else:
                    mk, mv = sm.group(1), unquote(sm.group(2)).strip()
                    if mk in meta:
                        errors.append(f"duplicate metadata key: {mk}")
                    if not mv:
                        errors.append(f"empty metadata value for key: {mk}")
                    meta[mk] = mv
                i += 1
            data[key] = meta
            continue

        data[key] = unquote(rest)
        i += 1

    return data, errors


def extract_slugs(md_text: str) -> set:
    slugs = set()
    counts = {}
    for _, line in iter_markdown_lines(md_text, skip_frontmatter=True):
        hm = HEADING_RE.match(line)
        if hm:
            raw_h = hm.group(2).strip().lower()
            base = re.sub(r"[^\w\s-]", "", raw_h).replace(" ", "-")
            n = counts.get(base, 0)
            counts[base] = n + 1
            slugs.add(base if n == 0 else f"{base}-{n}")
    return slugs


def validate_links(md_file: Path, skill_root: Path) -> list:
    errors = []
    text = md_file.read_text(encoding="utf-8")
    resolved_root = skill_root.resolve()
    slug_cache = {}
    for lineno, line in iter_markdown_lines(text, skip_frontmatter=(md_file.name == "SKILL.md")):
        cleaned = INLINE_CODE_RE.sub("", line)
        for raw_target in LINK_RE.findall(cleaned):
            tokens = raw_target.strip().split()
            if not tokens:
                errors.append(f"{md_file.name}:{lineno} empty link target")
                continue
            target = tokens[0].strip("<>")
            if target.startswith(("http://", "https://", "mailto:")):
                continue
            path_part, _, anchor = target.partition("#")
            if path_part:
                if Path(path_part).is_absolute():
                    errors.append(f"{md_file.name}:{lineno} absolute link not portable: {target}")
                    continue
                resolved = (md_file.parent / path_part).resolve()
                try:
                    resolved.relative_to(resolved_root)
                except ValueError:
                    errors.append(f"{md_file.name}:{lineno} link escapes skill directory: {target}")
                    continue
                if not resolved.exists():
                    errors.append(f"{md_file.name}:{lineno} broken link: {target}")
                    continue
                anchor_file = resolved
            else:
                anchor_file = md_file
            if anchor:
                if not anchor_file.is_file():
                    errors.append(f"{md_file.name}:{lineno} anchor target is not a file: {target}")
                    continue
                if anchor_file not in slug_cache:
                    slug_cache[anchor_file] = extract_slugs(anchor_file.read_text(encoding="utf-8"))
                if anchor not in slug_cache[anchor_file]:
                    errors.append(f"{md_file.name}:{lineno} broken anchor '#{anchor}' in {anchor_file.name}")
    return errors


def check_public_hygiene(path: Path, label: str) -> list:
    errors = []
    text = path.read_text(encoding="utf-8", errors="replace")
    seen_domains = set()
    for match in EMAIL_RE.finditer(text):
        domain = match.group(1).lower()
        if domain not in ALLOWED_EMAIL_DOMAINS and domain not in seen_domains:
            seen_domains.add(domain)
            errors.append(f"{label}: public hygiene violation (email domain '@{domain}')")
    for tok in BANNED_CS_TOKENS:
        if tok in text:
            errors.append(f"{label}: public hygiene violation ({tok!r})")
    return errors


def validate_repo_root(repo_root: Path) -> list:
    errors = []
    resolved_root = repo_root.resolve()
    required_files = ["README.md", "LICENSE", ".gitignore", ".agents/skills.json"]
    for rel in required_files:
        p = repo_root / rel
        if not p.is_file():
            errors.append(f"repo: missing required file {rel}")
        else:
            errors.extend(check_public_hygiene(p, rel))

    wf_dir = repo_root / ".github" / "workflows"
    wf_files = sorted(
        p for p in (wf_dir.iterdir() if wf_dir.is_dir() else [])
        if p.is_file() and p.suffix in (".yml", ".yaml")
    )
    if not wf_files:
        errors.append("repo: no workflow files found under .github/workflows")
    for wf in wf_files:
        errors.extend(check_public_hygiene(wf, str(wf.relative_to(repo_root))))

    skills_json = repo_root / ".agents" / "skills.json"
    if not skills_json.is_file():
        return errors
    try:
        cfg = json.loads(skills_json.read_text(encoding="utf-8"))
    except Exception as exc:
        errors.append(f".agents/skills.json: invalid JSON ({exc})")
        return errors
    entries = cfg.get("entries") if isinstance(cfg, dict) else None
    if not isinstance(entries, list) or not entries:
        errors.append(".agents/skills.json: 'entries' must be a non-empty list")
        return errors

    for idx, entry in enumerate(entries):
        if not isinstance(entry, dict) or not isinstance(entry.get("path"), str) or not entry["path"].strip():
            errors.append(f".agents/skills.json: entry[{idx}] missing non-empty 'path'")
            continue
        if Path(entry["path"]).is_absolute():
            errors.append(f".agents/skills.json: entry[{idx}] path must be relative")
            continue
        base_dir = (repo_root / entry["path"]).resolve()
        try:
            base_dir.relative_to(resolved_root)
        except ValueError:
            errors.append(f".agents/skills.json: entry[{idx}] path escapes repo root")
            continue
        if not base_dir.is_dir():
            errors.append(f".agents/skills.json: entry[{idx}] path does not exist: {entry['path']}")
            continue
        if "include_only" not in entry:
            continue
        inc = entry["include_only"]
        if not isinstance(inc, list) or not inc or not all(isinstance(s, str) and s.strip() for s in inc):
            errors.append(f".agents/skills.json: entry[{idx}] 'include_only' must be a non-empty string list")
            continue
        seen = set()
        for sname in inc:
            if not NAME_RE.match(sname):
                errors.append(f".agents/skills.json: invalid skill name in include_only: {sname!r}")
                continue
            if sname in seen:
                errors.append(f".agents/skills.json: duplicate skill name in include_only: {sname}")
                continue
            seen.add(sname)
            if not (base_dir / sname / "SKILL.md").is_file():
                errors.append(f".agents/skills.json: included skill missing SKILL.md: {sname}")
    return errors


def validate_skill_dir(skill_dir: Path) -> list:
    if skill_dir.is_symlink():
        return [f"{skill_dir.name}: symlinks not allowed in skills"]
    errors = []
    skill_md = skill_dir / "SKILL.md"
    if not skill_md.is_file():
        return [f"{skill_dir.name}: missing SKILL.md"]

    raw_bytes = skill_md.read_bytes()
    text = raw_bytes.decode("utf-8")
    line_count = len(text.splitlines())
    if line_count >= 500:
        errors.append(f"{skill_dir.name}: SKILL.md exceeds line limit ({line_count} >= 500)")
    if len(raw_bytes) >= 24576:
        errors.append(f"{skill_dir.name}: SKILL.md exceeds byte limit ({len(raw_bytes)} >= 24576)")

    fm, fm_errs = parse_frontmatter(text)
    errors.extend(f"{skill_dir.name}: {e}" for e in fm_errs)
    if fm is not None:
        name = fm.get("name", "")
        if not (1 <= len(name) <= 64) or not NAME_RE.match(name):
            errors.append(f"{skill_dir.name}: invalid name: {name!r}")
        elif name != skill_dir.name:
            errors.append(f"{skill_dir.name}: name {name!r} must match directory name {skill_dir.name!r}")

        desc = fm.get("description", "").strip()
        if not (1 <= len(desc) <= 1024):
            errors.append(f"{skill_dir.name}: description must be 1-1024 chars (got {len(desc)})")

        for opt_key in ("compatibility", "license"):
            if opt_key in fm and not (1 <= len(fm[opt_key].strip()) <= 500):
                errors.append(f"{skill_dir.name}: {opt_key} must be 1-500 chars")

        if "metadata" in fm and not isinstance(fm["metadata"], dict):
            errors.append(f"{skill_dir.name}: metadata must be a 1-level string map")

    md_files = [skill_md]
    refs_dir = skill_dir / "references"
    if refs_dir.is_dir():
        for entry in sorted(refs_dir.rglob("*")):
            if entry.is_symlink():
                continue
            if entry.is_dir():
                errors.append(f"{skill_dir.name}: references/ must be one level deep (found subdir {entry.relative_to(skill_dir)})")
            elif entry.suffix == ".md":
                md_files.append(entry)

    for md in md_files:
        errors.extend(f"{skill_dir.name}: {e}" for e in validate_links(md, skill_dir))

    scripts_dir = skill_dir / "scripts"
    if scripts_dir.is_dir():
        for sh in sorted(scripts_dir.glob("*.sh")):
            if not os.access(sh, os.X_OK):
                errors.append(f"{skill_dir.name}: script not executable: {sh.name}")
            first_line = sh.read_text(encoding="utf-8").splitlines()[0] if sh.stat().st_size else ""
            if not first_line.startswith("#!"):
                errors.append(f"{skill_dir.name}: script missing shebang: {sh.name}")
            rc = subprocess.run(["bash", "-n", str(sh)], capture_output=True, text=True)
            if rc.returncode != 0:
                errors.append(f"{skill_dir.name}: bash -n failed for {sh.name}: {rc.stderr.strip()}")

    for entry in sorted(skill_dir.rglob("*")):
        rel = entry.relative_to(skill_dir)
        if "__pycache__" in rel.parts or any(part.startswith(".") for part in rel.parts):
            continue
        if entry.is_symlink():
            errors.append(f"{skill_dir.name}/{rel}: symlinks not allowed in skills")
            continue
        if not entry.is_file():
            continue
        errors.extend(check_public_hygiene(entry, f"{skill_dir.name}/{rel}"))

    return errors


def run_negative_self_tests():
    cases = [
        ("unknown+dup key", "bad-skill", "---\nname: bad-skill\ndescription: ok\nname: bad-skill\nextra: 1\n---\n# Hi\n",
         {}, ["duplicate frontmatter key", "unexpected frontmatter key"]),
        ("bad name + mismatch", "bad-skill", "---\nname: Bad--Name\ndescription: ok\n---\n# Hi\n",
         {}, ["invalid name"]),
        ("name dir mismatch", "bad-skill", "---\nname: other-skill\ndescription: ok\n---\n# Hi\n",
         {}, ["must match directory name"]),
        ("description, compatibility & license bounds", "bad-skill",
         "---\nname: bad-skill\ndescription: >-\n  " + ("a" * 1030) + "\ncompatibility: \"   \"\nlicense: \"   \"\n---\n# Hi\n",
         {}, ["description must be 1-1024", "compatibility must be 1-500", "license must be 1-500"]),
        ("invalid metadata + byte limit", "bad-skill",
         "---\nname: bad-skill\ndescription: ok\nmetadata:\n  author: a\n    nested: b\n---\n# Hi\n" + ("x" * 25000) + "\n",
         {}, ["metadata must be a 1-level string map", "exceeds byte limit"]),
        ("oversized SKILL.md lines", "bad-skill",
         "---\nname: bad-skill\ndescription: ok\n---\n" + ("line\n" * 500),
         {}, ["exceeds line limit"]),
        ("broken link + anchor + escape + abs", "bad-skill",
         "---\nname: bad-skill\ndescription: ok\n---\n# Top\n[a](references/missing.md)\n[b](#nope)\n[c](../outside.md)\n[d](/etc/hosts)\n",
         {}, ["broken link", "broken anchor", "escapes skill directory", "absolute link not portable"]),
        ("nested references + bad scripts", "bad-skill",
         "---\nname: bad-skill\ndescription: ok\n---\n# Top\n",
         {"references/sub/deep.md": "# Deep\n", "scripts/noexec.sh": "#!/usr/bin/env bash\necho hi\n",
          "scripts/syntax.sh": ("#!/usr/bin/env bash\nif true; then\n", True)},
         ["one level deep", "not executable", "bash -n failed"]),
        ("public hygiene leak in skill", "bad-skill",
         "---\nname: bad-skill\ndescription: ok\n---\n# Top\n",
         {"references/leak.md": "Allowed dev@example.com; leaked alice@Corp.io at /Users/alice/repo\n"},
         ["public hygiene violation (email domain '@corp.io')", "public hygiene violation ('/Users/')"]),
    ]
    ok = True
    with tempfile.TemporaryDirectory() as td:
        for label, dirname, skill_content, extra_files, expected_subs in cases:
            sdir = Path(td) / label.replace(" ", "_") / dirname
            sdir.mkdir(parents=True)
            (sdir / "SKILL.md").write_text(skill_content, encoding="utf-8")
            for rel, val in extra_files.items():
                p = sdir / rel
                p.parent.mkdir(parents=True, exist_ok=True)
                if isinstance(val, tuple):
                    p.write_text(val[0], encoding="utf-8")
                    if val[1]:
                        p.chmod(p.stat().st_mode | stat.S_IXUSR)
                else:
                    p.write_text(val, encoding="utf-8")
            errs = validate_skill_dir(sdir)
            joined = "\n".join(errs)
            missing = [sub for sub in expected_subs if sub not in joined]
            if missing:
                print(f"  [FAIL] negative self-test '{label}' missing {missing}; got:\n{joined}", file=sys.stderr)
                ok = False
            else:
                print(f"  [PASS] validator negative self-test: {label}")

        # Negative self-tests for symlinks inside a skill and symlinked skill root
        sym_skill = Path(td) / "symlink_in_skill" / "bad-skill"
        (sym_skill / "references").mkdir(parents=True)
        (sym_skill / "SKILL.md").write_text("---\nname: bad-skill\ndescription: ok\n---\n# Top\n", encoding="utf-8")
        os.symlink("/Users/alice/private.md", sym_skill / "references" / "leak.md")
        sym_errs = "\n".join(validate_skill_dir(sym_skill))
        sym_target = Path(td) / "external_skill_target"
        sym_target.mkdir(parents=True)
        (sym_target / "SKILL.md").write_text("---\nname: root-sym\ndescription: ok\n---\n# Top\n", encoding="utf-8")
        sym_root = Path(td) / "symlink_root" / "root-sym"
        sym_root.parent.mkdir(parents=True)
        os.symlink(sym_target, sym_root)
        sym_root_errs = "\n".join(validate_skill_dir(sym_root))
        if "symlinks not allowed in skills" not in sym_errs or "symlinks not allowed in skills" not in sym_root_errs:
            print(f"  [FAIL] negative self-test 'symlink in skill / root' missing expected error; got:\n{sym_errs}\n{sym_root_errs}", file=sys.stderr)
            ok = False
        else:
            print("  [PASS] validator negative self-test: symlink in skill and skill root")

        # Negative self-test for root repo hygiene & .agents/skills.json validation
        bad_repo = Path(td) / "bad_repo"
        (bad_repo / ".agents").mkdir(parents=True)
        (bad_repo / "skills").mkdir(parents=True)
        (bad_repo / "README.md").write_text("Allowed docs@example.com; leaked bob@Company.org at /Users/bob/repo\n", encoding="utf-8")
        (bad_repo / ".agents" / "skills.json").write_text(
            json.dumps({
                "entries": [
                    {"path": "../outside"},
                    {"path": "skills", "include_only": ["../escape", "missing-skill", "missing-skill"]},
                ]
            }),
            encoding="utf-8",
        )
        root_errs = "\n".join(validate_repo_root(bad_repo))
        expected_root = [
            "missing required file LICENSE",
            "missing required file .gitignore",
            "no workflow files found",
            "public hygiene violation (email domain '@company.org')",
            "public hygiene violation ('/Users/')",
            "path escapes repo root",
            "invalid skill name in include_only: '../escape'",
            "duplicate skill name in include_only: missing-skill",
            "included skill missing SKILL.md: missing-skill",
        ]
        missing_root = [sub for sub in expected_root if sub not in root_errs]
        if "@example.com" in root_errs:
            missing_root.append("unexpected false positive on @example.com")
        # Also exercise workflow file hygiene loop
        (bad_repo / ".github" / "workflows").mkdir(parents=True)
        (bad_repo / ".github" / "workflows" / "ci.yml").write_text("# carol@acme.dev\n", encoding="utf-8")
        wf_errs = "\n".join(validate_repo_root(bad_repo))
        if "public hygiene violation (email domain '@acme.dev')" not in wf_errs:
            missing_root.append("workflow public hygiene violation (email domain '@acme.dev')")
        if missing_root:
            print(f"  [FAIL] negative self-test 'repo root hygiene & skills.json' missing {missing_root}; got:\n{root_errs}\n{wf_errs}", file=sys.stderr)
            ok = False
        else:
            print("  [PASS] validator negative self-test: repo root hygiene & skills.json")
    return ok


repo_root = Path(sys.argv[1])
skills_root = repo_root / "skills"
if not skills_root.is_dir():
    print(f"  [FAIL] skills directory missing: {skills_root}", file=sys.stderr)
    sys.exit(1)

skill_dirs = sorted(p for p in skills_root.iterdir() if p.is_dir())
if not skill_dirs:
    print(f"  [FAIL] no skills found under {skills_root}", file=sys.stderr)
    sys.exit(1)

all_ok = True
root_errs = validate_repo_root(repo_root)
if root_errs:
    all_ok = False
    for e in root_errs:
        print(f"  [FAIL] {e}", file=sys.stderr)
else:
    print("  [PASS] repo root hygiene, LICENSE, .gitignore & .agents/skills.json")

for sdir in skill_dirs:
    errs = validate_skill_dir(sdir)
    if errs:
        all_ok = False
        for e in errs:
            print(f"  [FAIL] {e}", file=sys.stderr)
    else:
        print(f"  [PASS] agentskills.io compliance: skills/{sdir.name}")

if not run_negative_self_tests():
    all_ok = False

sys.exit(0 if all_ok else 1)
PY
then
  SUITE_A_OK=0
fi

# ==============================================================================
# Suite B: Hermetic Unit Tests for preflight_phase5.sh
# ==============================================================================
printf '\n=== Suite B: preflight_phase5.sh unit tests ===\n'

TMP_BASE="${TMPDIR:-/tmp}"
TMP_ROOT="$(mktemp -d "${TMP_BASE%/}/tenn-dev-test.XXXXXX")"
TMP_ROOT="$(cd "$TMP_ROOT" && pwd -P)"
trap 'rm -rf "$TMP_ROOT"' EXIT

# Isolate git environment completely from host config or active git hooks
LOCAL_GIT_VARS="$(git rev-parse --local-env-vars || true)"
if [ -n "$LOCAL_GIT_VARS" ]; then
  # shellcheck disable=SC2086
  unset $LOCAL_GIT_VARS
fi
mkdir -p "$TMP_ROOT/home"
export HOME="$TMP_ROOT/home"
export GIT_CONFIG_GLOBAL=/dev/null
export GIT_CONFIG_SYSTEM=/dev/null
export GIT_CONFIG_NOSYSTEM=1
export GIT_TERMINAL_PROMPT=0
export GIT_CEILING_DIRECTORIES="$TMP_ROOT"
export GIT_AUTHOR_NAME="test-user"
export GIT_AUTHOR_EMAIL="test@example.com"
export GIT_COMMITTER_NAME="test-user"
export GIT_COMMITTER_EMAIL="test@example.com"
export GIT_EXEC_PATH

# Build restricted tool PATHs (explicitly excluding host coderabbit / scanners / python3)
NO_PY_BIN="$TMP_ROOT/bin-nopy"
PY_BIN="$TMP_ROOT/bin-pyonly"
mkdir -p "$NO_PY_BIN" "$PY_BIN"
ln -s "$REAL_BASH" "$NO_PY_BIN/bash"
for tool in git sed wc tr grep head cat awk env dirname; do
  ln -s "$(command -v "$tool")" "$NO_PY_BIN/$tool"
done
if command -v timeout >/dev/null 2>&1; then
  ln -s "$(command -v timeout)" "$NO_PY_BIN/timeout"
elif command -v gtimeout >/dev/null 2>&1; then
  ln -s "$(command -v gtimeout)" "$NO_PY_BIN/gtimeout"
fi
ln -s "$REAL_PYTHON3" "$PY_BIN/python3"
WITH_PY_BIN="$PY_BIN:$NO_PY_BIN"

# Preconditions: verify restricted PATHs truly hide python3 / coderabbit
if PATH="$NO_PY_BIN" command -v python3 >/dev/null 2>&1; then
  fail "precondition: NO_PY_BIN must not contain python3"
  exit 1
else
  pass "precondition: NO_PY_BIN excludes python3"
fi
if PATH="$WITH_PY_BIN" command -v coderabbit >/dev/null 2>&1; then
  fail "precondition: WITH_PY_BIN must not contain coderabbit"
  exit 1
else
  pass "precondition: WITH_PY_BIN excludes host coderabbit"
fi

run_preflight() {
  local path_val="$1"
  shift
  PF_OUT="" PF_ERR="" PF_RC=0
  local err_file="$TMP_ROOT/last.stderr"
  PF_OUT="$(env PATH="$path_val" "$REAL_BASH" "$PREFLIGHT" "$@" 2>"$err_file")" || PF_RC=$?
  PF_ERR="$(cat "$err_file")"
}

init_repo() {
  local dir="$1"
  mkdir -p "$dir"
  git -C "$dir" init -q
  git -C "$dir" symbolic-ref HEAD refs/heads/main
}

git_commit() {
  local dir="$1" msg="$2"
  git -C "$dir" -c commit.gpgsign=false -c core.hooksPath=/dev/null commit -q -m "$msg"
}

make_cr_mock() {
  local dir="$1" log_file="$2" ver_out="$3" auth_out="$4" auth_rc="$5"
  mkdir -p "$dir"
  cat >"$dir/coderabbit" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$log_file"
if [ "\${1:-}" = "--version" ]; then
  printf '%s\n' "$ver_out"
  printf 'second line ignored\n'
  exit 0
fi
printf '%s\n' '$auth_out'
exit $auth_rc
EOF
  chmod +x "$dir/coderabbit"
}

# 1. CLI flags & exit codes
run_preflight "$WITH_PY_BIN" --help
assert_eq "CLI --help exit code" "0" "$PF_RC"
assert_contains "CLI --help lists Exit Codes" "Exit Codes:" "$PF_OUT"

run_preflight "$WITH_PY_BIN" --bogus-flag
assert_eq "CLI unknown flag exit code" "2" "$PF_RC"
assert_contains "CLI unknown flag stderr" "unknown argument" "$PF_ERR"

run_preflight "$WITH_PY_BIN" --repo
assert_eq "CLI missing --repo value exit code" "2" "$PF_RC"

run_preflight "$WITH_PY_BIN" --base ""
assert_eq "CLI empty --base value exit code" "2" "$PF_RC"

run_preflight "$WITH_PY_BIN" --base -x
assert_eq "CLI leading-dash --base exit code" "2" "$PF_RC"
assert_contains "CLI leading-dash --base stderr" "must not start with '-'" "$PF_ERR"

run_preflight "$WITH_PY_BIN" --repo "$TMP_ROOT/does-not-exist"
assert_eq "missing --repo dir exit code" "1" "$PF_RC"
assert_eq "missing --repo dir empty stdout" "" "$PF_OUT"
assert_contains "missing --repo dir stderr" "does not exist" "$PF_ERR"

# 2. Non-git directory handling (also verifies probes are skipped)
NON_GIT_DIR="$TMP_ROOT/non-git-dir"
mkdir -p "$NON_GIT_DIR"
CR_NONGIT_LOG="$TMP_ROOT/cr-nongit.log"
make_cr_mock "$TMP_ROOT/bin-cr-nongit" "$CR_NONGIT_LOG" "1.0" '{"authenticated": true}' 0

run_preflight "$TMP_ROOT/bin-cr-nongit:$WITH_PY_BIN" --repo "$NON_GIT_DIR"
assert_eq "non-git dir exit code" "1" "$PF_RC"
assert_eq "non-git dir empty stdout" "" "$PF_OUT"
assert_contains "non-git dir stderr" "not a git repository" "$PF_ERR"
if [ -e "$CR_NONGIT_LOG" ]; then
  fail "non-git dir must skip CodeRabbit probe"
else
  pass "non-git dir skips CodeRabbit probe"
fi

# 3. Git diff detection & strict .git/index read-only invariant
REPO1="$TMP_ROOT/repo-diff"
init_repo "$REPO1"
printf 'v1\n' >"$REPO1/base.txt"
git -C "$REPO1" add base.txt
git_commit "$REPO1" "init"

# Touch tracked file with old mtime so git would refresh .git/index if not read-only
touch -t 202001010000 "$REPO1/base.txt"
IDX_BEFORE="$(cksum "$REPO1/.git/index")"
run_preflight "$WITH_PY_BIN" --repo "$REPO1"
IDX_AFTER="$(cksum "$REPO1/.git/index")"
assert_eq "clean repo exit code" "0" "$PF_RC"
assert_eq "preflight leaves .git/index untouched (strictly read-only)" "$IDX_BEFORE" "$IDX_AFTER"
assert_json "clean stat-dirty repo reports no false changes" "$PF_OUT" \
  git.is_repo=true git.current_branch=main git.base_branch=main \
  git.committed_files_count=0 git.staged_files_count=0 \
  git.unstaged_files_count=0 git.untracked_files_count=0 git.has_changes=false

# Feature branch with committed, staged, unstaged, untracked (nested subdir) changes
git -C "$REPO1" checkout -q -b feat/test
printf 'committed\n' >"$REPO1/committed.txt"
git -C "$REPO1" add committed.txt
git_commit "$REPO1" "add committed"
printf 'staged\n' >"$REPO1/staged.txt"
git -C "$REPO1" add staged.txt
printf 'v2\n' >"$REPO1/base.txt"
mkdir -p "$REPO1/sub"
printf 'untracked\n' >"$REPO1/sub/new file.txt"

STATUS_BEFORE="$(git -C "$REPO1" status --porcelain)"
run_preflight "$WITH_PY_BIN" --repo "$REPO1"
STATUS_AFTER="$(git -C "$REPO1" status --porcelain)"
assert_eq "dirty feature branch exit code" "0" "$PF_RC"
assert_eq "preflight preserves git status" "$STATUS_BEFORE" "$STATUS_AFTER"
assert_json "dirty feature branch diff counts" "$PF_OUT" \
  git.committed_files_count=1 git.staged_files_count=1 \
  git.unstaged_files_count=1 git.untracked_files_count=1 git.has_changes=true

# Explicit --base valid vs invalid
git -C "$REPO1" branch release main
run_preflight "$WITH_PY_BIN" --repo "$REPO1" --base release
assert_eq "explicit valid --base exit code" "0" "$PF_RC"
assert_json "explicit valid --base JSON" "$PF_OUT" git.base_branch=release git.committed_files_count=1

run_preflight "$WITH_PY_BIN" --repo "$REPO1" --base nonexistent-ref
assert_eq "invalid --base exit code" "1" "$PF_RC"
assert_eq "invalid --base empty stdout" "" "$PF_OUT"
assert_contains "invalid --base stderr" "base branch ref not found" "$PF_ERR"

# Unborn HEAD with staged & untracked file (must not crash under pipefail)
REPO_UNBORN="$TMP_ROOT/repo-unborn"
init_repo "$REPO_UNBORN"
printf 'staged\n' >"$REPO_UNBORN/a.txt"
git -C "$REPO_UNBORN" add a.txt
printf 'untracked\n' >"$REPO_UNBORN/b.txt"
run_preflight "$WITH_PY_BIN" --repo "$REPO_UNBORN"
assert_eq "unborn HEAD exit code" "0" "$PF_RC"
assert_json "unborn HEAD diff counts" "$PF_OUT" \
  git.committed_files_count=0 git.staged_files_count=1 git.untracked_files_count=1 git.has_changes=true

# Orphan branch / unrelated histories (no merge-base)
REPO_ORPHAN="$TMP_ROOT/repo-orphan"
init_repo "$REPO_ORPHAN"
printf 'main\n' >"$REPO_ORPHAN/m.txt"
git -C "$REPO_ORPHAN" add m.txt
git_commit "$REPO_ORPHAN" "main commit"
git -C "$REPO_ORPHAN" checkout -q --orphan orphan-branch
git -C "$REPO_ORPHAN" rm -rfq .
printf 'orphan\n' >"$REPO_ORPHAN/o.txt"
git -C "$REPO_ORPHAN" add o.txt
git_commit "$REPO_ORPHAN" "orphan commit"

run_preflight "$WITH_PY_BIN" --repo "$REPO_ORPHAN"
assert_eq "orphan branch auto-base exit code" "0" "$PF_RC"
assert_json "orphan branch committed count" "$PF_OUT" git.committed_files_count=0
assert_contains "orphan branch auto-base warning" "no common ancestor" "$PF_ERR"

run_preflight "$WITH_PY_BIN" --repo "$REPO_ORPHAN" --base main
assert_eq "orphan branch explicit --base exit code" "1" "$PF_RC"
assert_eq "orphan branch explicit --base empty stdout" "" "$PF_OUT"
assert_contains "orphan branch explicit --base stderr" "no common ancestor" "$PF_ERR"

# No base branch resolvable (e.g. non-standard default branch 'trunk')
REPO_NOBASE="$TMP_ROOT/repo-nobase"
init_repo "$REPO_NOBASE"
git -C "$REPO_NOBASE" symbolic-ref HEAD refs/heads/trunk
printf 't\n' >"$REPO_NOBASE/t.txt"
git -C "$REPO_NOBASE" add t.txt
git_commit "$REPO_NOBASE" "trunk commit"
run_preflight "$WITH_PY_BIN" --repo "$REPO_NOBASE"
assert_eq "no-base repo exit code" "0" "$PF_RC"
assert_json "no-base repo JSON" "$PF_OUT" git.base_branch= git.committed_files_count=0
assert_contains "no-base repo warning" "pass --base" "$PF_ERR"

# Remote-only refs/remotes/origin/main fallback (no local main branch)
REPO_REMOTE="$TMP_ROOT/repo-remote-only"
init_repo "$REPO_REMOTE"
printf 'base\n' >"$REPO_REMOTE/r.txt"
git -C "$REPO_REMOTE" add r.txt
git_commit "$REPO_REMOTE" "base"
BASE_COMMIT="$(git -C "$REPO_REMOTE" rev-parse HEAD)"
git -C "$REPO_REMOTE" update-ref refs/remotes/origin/main "$BASE_COMMIT"
git -C "$REPO_REMOTE" checkout -q -b feat/remote-only
git -C "$REPO_REMOTE" branch -D main >/dev/null
printf 'feat\n' >"$REPO_REMOTE/f.txt"
git -C "$REPO_REMOTE" add f.txt
git_commit "$REPO_REMOTE" "feat"

CR_AUTH_LOG="$TMP_ROOT/cr-auth.log"
make_cr_mock "$TMP_ROOT/bin-cr-auth" "$CR_AUTH_LOG" "coderabbit 1.2.3" '{"authenticated": true}' 0

run_preflight "$TMP_ROOT/bin-cr-auth:$WITH_PY_BIN" --repo "$REPO_REMOTE"
assert_eq "remote-only origin/main auto-detect exit code" "0" "$PF_RC"
assert_json "remote-only origin/main auto-detect JSON" "$PF_OUT" \
  git.base_branch=main git.committed_files_count=1 git.has_changes=true \
  "recommendation.command=coderabbit review --agent --gate major --base origin/main"

run_preflight "$WITH_PY_BIN" --repo "$REPO_REMOTE" --base main
assert_eq "remote-only explicit --base main exit code" "0" "$PF_RC"
assert_json "remote-only explicit --base main JSON" "$PF_OUT" git.base_branch=main git.committed_files_count=1

# Dangling origin/HEAD falls through to existing local/remote candidate branch, plus staged git mv rename
git -C "$REPO_REMOTE" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/deleted-master
git -C "$REPO_REMOTE" mv r.txt r-renamed.txt
run_preflight "$WITH_PY_BIN" --repo "$REPO_REMOTE"
assert_eq "dangling origin/HEAD + staged rename exit code" "0" "$PF_RC"
assert_json "dangling origin/HEAD falls back & counts rename once" "$PF_OUT" \
  git.base_branch=main git.committed_files_count=1 git.staged_files_count=1 git.unstaged_files_count=0

# 4. Mocked CodeRabbit CLI (absent / auth true / auth false / error / quoting)
run_preflight "$WITH_PY_BIN" --repo "$REPO1"
assert_json "coderabbit absent JSON" "$PF_OUT" \
  coderabbit.available=false coderabbit.status=not_installed \
  recommendation.engine=native_adversarial recommendation.command=

rm -f "$CR_AUTH_LOG"
run_preflight "$TMP_ROOT/bin-cr-auth:$WITH_PY_BIN" --repo "$REPO1"
assert_eq "coderabbit auth true exit code" "0" "$PF_RC"
assert_json "coderabbit auth true with untracked" "$PF_OUT" \
  coderabbit.available=true coderabbit.authenticated=true \
  "coderabbit.version=coderabbit 1.2.3" recommendation.engine=coderabbit \
  "recommendation.command=coderabbit review --agent --gate major --base main --include-untracked"

# Without untracked files: omit --include-untracked
rm -rf "$REPO1/sub"
run_preflight "$TMP_ROOT/bin-cr-auth:$WITH_PY_BIN" --repo "$REPO1"
assert_json "coderabbit auth true without untracked" "$PF_OUT" \
  "recommendation.command=coderabbit review --agent --gate major --base main"

# Verify mock actually ran and was strictly read-only (never invoked with review or login)
if [ ! -s "$CR_AUTH_LOG" ]; then
  fail "coderabbit mock log was empty or missing"
elif grep -Eq '(^|[[:space:]])(review|login)([[:space:]]|$)' "$CR_AUTH_LOG"; then
  fail "coderabbit mock received write/review command: $(cat "$CR_AUTH_LOG")"
else
  pass "coderabbit mock strictly read-only (--version and auth status only)"
fi

# Shell metacharacter branch injection test (verified safely via shlex.split, no eval)
META_BRANCH="a;touch\$IFS'pwn'"
git -C "$REPO1" branch "$META_BRANCH" main
run_preflight "$TMP_ROOT/bin-cr-auth:$WITH_PY_BIN" --repo "$REPO1" --base "$META_BRANCH"
assert_eq "metachar branch exit code" "0" "$PF_RC"
if "$REAL_PYTHON3" -c '
import json, shlex, sys
cmd = json.loads(sys.argv[1])["recommendation"]["command"]
toks = shlex.split(cmd)
assert len(toks) == 7 and toks[-1] == sys.argv[2], f"unexpected tokens: {toks!r}"
' "$PF_OUT" "$META_BRANCH"; then
  pass "metachar branch safely single-quoted (verified via shlex.split)"
else
  fail "metachar branch quoting failed"
fi

# Unauthenticated mock (exits non-zero with {"authenticated": false})
make_cr_mock "$TMP_ROOT/bin-cr-unauth" "$TMP_ROOT/cr-unauth.log" "coderabbit 1.2.3" '{"authenticated": false}' 1
run_preflight "$TMP_ROOT/bin-cr-unauth:$WITH_PY_BIN" --repo "$REPO1"
assert_json "coderabbit unauthenticated JSON" "$PF_OUT" \
  coderabbit.available=true coderabbit.authenticated=false coderabbit.status=unauthenticated \
  recommendation.engine=native_adversarial recommendation.command=

# Broken / garbage auth output
make_cr_mock "$TMP_ROOT/bin-cr-err" "$TMP_ROOT/cr-err.log" "coderabbit 1.2.3" 'network timeout garbage' 1
run_preflight "$TMP_ROOT/bin-cr-err:$WITH_PY_BIN" --repo "$REPO1"
assert_json "coderabbit auth error JSON" "$PF_OUT" \
  coderabbit.available=true coderabbit.authenticated=false coderabbit.status=auth_check_unavailable \
  recommendation.engine=native_adversarial recommendation.command=

# 5. local_scanners (0/1/2+), broken python3 shim, & POSIX fallback parity
SCAN1_BIN="$TMP_ROOT/bin-scan1"
SCAN2_BIN="$TMP_ROOT/bin-scan2"
mkdir -p "$SCAN1_BIN" "$SCAN2_BIN"
printf '#!/usr/bin/env bash\nexit 0\n' >"$SCAN1_BIN/ruff"
cp "$SCAN1_BIN/ruff" "$SCAN2_BIN/ruff"
printf '#!/usr/bin/env bash\nexit 0\n' >"$SCAN2_BIN/shellcheck"
chmod +x "$SCAN1_BIN/ruff" "$SCAN2_BIN/ruff" "$SCAN2_BIN/shellcheck"

run_preflight "$WITH_PY_BIN" --repo "$REPO1"
assert_json "python mode 0 scanners" "$PF_OUT" local_scanners=
run_preflight "$SCAN1_BIN:$WITH_PY_BIN" --repo "$REPO1"
assert_json "python mode 1 scanner" "$PF_OUT" local_scanners=ruff
run_preflight "$SCAN2_BIN:$WITH_PY_BIN" --repo "$REPO1"
assert_json "python mode 2 scanners" "$PF_OUT" local_scanners=ruff,shellcheck

# Broken python3 shim (e.g. macOS stub exiting 1) must fall back cleanly to POSIX JSON
BROKEN_PY_BIN="$TMP_ROOT/bin-broken-py"
mkdir -p "$BROKEN_PY_BIN"
printf '#!/usr/bin/env bash\necho "xcode-select: error" >&2\nexit 1\n' >"$BROKEN_PY_BIN/python3"
chmod +x "$BROKEN_PY_BIN/python3"
run_preflight "$BROKEN_PY_BIN:$NO_PY_BIN" --repo "$REPO1"
assert_eq "broken python3 shim falls back to POSIX with rc=0" "0" "$PF_RC"
assert_json "broken python3 shim emits valid JSON" "$PF_OUT" git.is_repo=true git.has_changes=true

# POSIX fallback without python3 on special-char repo path + special chars (\r, \t, ", \, ANSI) in version
SPECIAL_REPO="$TMP_ROOT/repo \"quote\" \\bs	tab"
init_repo "$SPECIAL_REPO"
printf 'hi\n' >"$SPECIAL_REPO/f.txt"
git -C "$SPECIAL_REPO" add f.txt
git_commit "$SPECIAL_REPO" "init"

CR_SPEC_BIN="$TMP_ROOT/bin-cr-spec"
mkdir -p "$CR_SPEC_BIN"
cat >"$CR_SPEC_BIN/coderabbit" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
  printf 'cr "1.0" \\test\t\033ok\r\n'
  exit 0
fi
printf '{"authenticated": true}\n'
EOF
chmod +x "$CR_SPEC_BIN/coderabbit"

run_preflight "$CR_SPEC_BIN:$SCAN2_BIN:$NO_PY_BIN" --repo "$SPECIAL_REPO"
assert_eq "POSIX fallback (no python3) exit code" "0" "$PF_RC"
assert_json "POSIX fallback special-char path + version escaping + control strip" "$PF_OUT" \
  "git.repo_root=$SPECIAL_REPO" local_scanners=ruff,shellcheck recommendation.engine=coderabbit \
  "coderabbit.version=$(printf 'cr "1.0" \\test\tok\r')"

run_preflight "$NO_PY_BIN" --repo "$REPO1"
assert_json "POSIX fallback 0 scanners" "$PF_OUT" local_scanners=
run_preflight "$SCAN1_BIN:$NO_PY_BIN" --repo "$REPO1"
assert_json "POSIX fallback 1 scanner" "$PF_OUT" local_scanners=ruff

# Full Python-vs-POSIX parity check on dirty repo with metachar --base + authenticated CodeRabbit + scanners
run_preflight "$TMP_ROOT/bin-cr-auth:$SCAN2_BIN:$WITH_PY_BIN" --repo "$REPO1" --base "$META_BRANCH"
PF_PY_DIRTY="$PF_OUT"
run_preflight "$TMP_ROOT/bin-cr-auth:$SCAN2_BIN:$NO_PY_BIN" --repo "$REPO1" --base "$META_BRANCH"
PF_NOPY_DIRTY="$PF_OUT"
if "$REAL_PYTHON3" -c 'import json, sys; assert json.loads(sys.argv[1]) == json.loads(sys.argv[2])' "$PF_PY_DIRTY" "$PF_NOPY_DIRTY"; then
  pass "POSIX fallback JSON matches Python JSON on dirty repo + metachar branch + CodeRabbit"
else
  fail "POSIX fallback JSON diverged from Python JSON"
fi

if [ "$SUITE_A_OK" -eq 1 ]; then
  printf '\nSuite A: PASS | Suite B: %d passed, %d failed\n' "$PASS_COUNT" "$FAIL_COUNT"
else
  printf '\nSuite A: FAIL | Suite B: %d passed, %d failed\n' "$PASS_COUNT" "$FAIL_COUNT" >&2
fi
[ "$SUITE_A_OK" -eq 1 ] && [ "$FAIL_COUNT" -eq 0 ]
