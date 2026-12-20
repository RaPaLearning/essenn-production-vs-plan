#!/usr/bin/env bash
# guard-my-code.sh — deterministic quality & security gate for a codebase.
#
# Read-only scanner: takes a target folder, runs deterministic tools, and
# writes every tool's raw output to an output directory. The main artifact is
# report.txt — the concatenated output of all tools, in a stable order.
#
# Based on guard-my-code.sh with these changes:
#   - jscpd / duplicate-code detection removed
#   - formatting is check-only (ruff format --check), never mutates the target
#   - runs checks in parallel (GUARD_JOBS, default 4) with deterministic report order
#   - Semgrep runs bundled local rules (fast, offline); p/python registry rules
#     are opt-in with --semgrep-registry or GUARD_SEMGREP_REGISTRY=1
#   - secret scanning works without a .secrets.baseline (working-tree scan)
#   - gitleaks, hadolint and actionlint binaries are fetched on demand (pinned)
#   - all generated files (logs, cache, coverage, CVE state) stay in the output dir
#
# Usage: ./guard-my-code.sh <target-dir> [-o <output-dir>] [options]
#   -o, --output DIR  where artifacts go (default: <target-dir>-guard-output)
#   --fast            skip slow checks (sast, tests)
#   --only a,b,c      run only the named checks
#   --skip a,b,c      skip the named checks
#   --list            list checks and exit
#   --strict          treat missing tools / skipped checks as failures
#   --offline         never download tools; skip checks whose tool is absent
#   --semgrep-registry  also load registry rules (p/python; needs network, slower)
#   --no-color        plain output
#   -h, --help        this help
#
# Env overrides:
#   GUARD_JOBS=4             parallel check workers
#   GUARD_COVERAGE_MIN=100   minimum coverage percentage
#   GUARD_VULTURE_CONF=80    vulture min-confidence (0-100)
#   GUARD_XENON_MAX=C        max allowed radon complexity (A-F)
#   GUARD_MAX_FINDINGS=8     max finding lines shown per failed check
#   GUARD_TEST_CMD=""        custom command that must produce coverage data
#   GUARD_PYTHON=""          interpreter (default: target .venv/bin/python or python3)
#   GUARD_CVE_STATE=""       CVE tracker state (default: <output>/cve-state.json)
#   GUARD_CVE_WAIVERS=""     waivers (default: <target>/.guard/cve-waivers.json
#                            if present, else <output>/cve-waivers.json)
#   GUARD_SEMGREP_REGISTRY=0 load semgrep p/python registry rules too (network)
#   GUARD_SEMGREP_CONFIGS="p/python"  registry configs when registry is enabled
#   GUARD_TOOL_CACHE=~/.cache/guard-my-code/bin  binary tool cache
#   GUARD_GITLEAKS_VERSION, GUARD_HADOLINT_VERSION, GUARD_ACTIONLINT_VERSION
#
# Outputs (under the output directory):
#   report.txt        concatenated raw output of all selected checks
#   summary.txt       plain-text pass/fail summary + findings for failed checks
#   summary.md        Markdown summary for GitHub step summaries
#   findings.tsv      check<TAB>one-line finding for each failed check
#   results.tsv       status, check, exit code, duration, description
#   logs/<check>.log  per-check raw output
#   coverage-html/    coverage report when tests ran
#
# Exit status: 0 if all selected checks pass (or skip without --strict), 1 if
# any check fails, 2 on usage errors.
#
# Requires: bash 4.4+, GNU find/xargs. Linux/macOS. Uses uvx/npx if present.

set -Eeuo pipefail

COVERAGE_MIN="${GUARD_COVERAGE_MIN:-100}"
VULTURE_CONF="${GUARD_VULTURE_CONF:-80}"
XENON_MAX="${GUARD_XENON_MAX:-C}"
JOBS="${GUARD_JOBS:-4}"
STRICT="${GUARD_STRICT:-0}"
OFFLINE="${GUARD_OFFLINE:-0}"
SEMGREP_REGISTRY="${GUARD_SEMGREP_REGISTRY:-0}"
FAST=0
ONLY=""
SKIP=""
LIST=0
NO_COLOR="${NO_COLOR:-}"
TARGET_DIR=""
OUT_DIR=""

# Pinned Go-binary tool releases (bootstrapped into GUARD_TOOL_CACHE when online).
GITLEAKS_VERSION="${GUARD_GITLEAKS_VERSION:-8.30.1}"
HADOLINT_VERSION="${GUARD_HADOLINT_VERSION:-2.17.0}"
ACTIONLINT_VERSION="${GUARD_ACTIONLINT_VERSION:-1.7.12}"
TOOL_CACHE="${GUARD_TOOL_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/guard-my-code/bin}"

CHECK_ORDER=(
  format syntax shell lint types deadcode security sast secrets
  deps cve lockfile complexity spelling markdown yaml docker ci hygiene tests
)
FAST_SKIP="sast,tests"

SH_FILES=()
PY_FILES=()
MD_FILES=()
YAML_FILES=()
DOCKER_FILES=()
CI_FILES=()

PASS_N=0
FAIL_N=0
SKIP_N=0
RESULTS=""

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SEMGREP_LOCAL_RULES="$SCRIPT_DIR/semgrep-rules.yml"
PY="${GUARD_PYTHON:-}"
LOG_DIR=""
WORK_DIR=""
CACHE_DIR=""
REPORT_FILE=""
SUMMARY_FILE=""
SUMMARY_MD=""
FINDINGS_FILE=""
RESULTS_FILE=""
CVE_STATE=""
CVE_WAIVERS=""

# ── helpers ───────────────────────────────────────────────────────────────

die() { printf 'guard-my-code: %s\n' "$*" >&2; exit 2; }

usage() {
  sed -n '2,/^set -Eeuo pipefail/p' "$0" | sed 's/^# \{0,1\}//; $d'
}

have() { command -v "$1" >/dev/null 2>&1; }

setup_colors() {
  if [[ -n "$NO_COLOR" ]] || [[ ! -t 1 ]]; then
    C_RESET=""; C_BOLD=""; C_DIM=""; C_RED=""; C_GREEN=""; C_YELLOW=""; C_CYAN=""
  else
    C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'; C_DIM=$'\033[2m'
    C_RED=$'\033[31m'; C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'; C_CYAN=$'\033[36m'
  fi
}

norm_list() { # "a, b" -> ",a,b,"
  local s
  s=$(printf '%s' "$1" | tr -d ' ')
  s="${s#,}"; s="${s%,}"
  [[ -n "$s" ]] && printf ',%s,' "$s" || printf ''
}

desc_of() {
  case "$1" in
    format)     echo "ruff format --check (read-only)" ;;
    syntax)     echo "parse every Python file and bash -n every shell script" ;;
    shell)      echo "shellcheck + shfmt diff for shell scripts" ;;
    lint)       echo "ruff check" ;;
    types)      echo "pyright static type checking" ;;
    deadcode)   echo "vulture dead code (confidence ${VULTURE_CONF}%)" ;;
    security)   echo "bandit insecure-code patterns" ;;
    sast)       echo "semgrep SAST (bundled rules; registry rules optional)" ;;
    secrets)    echo "detect-secrets + gitleaks working-tree secret scan" ;;
    deps)       echo "deptry dependency issues (missing DEP001, unused DEP002, ...)" ;;
    cve)        echo "CVE tracker: new/reopened/open/resolved advisories + waivers" ;;
    lockfile)   echo "uv lock --check (lockfile is up to date)" ;;
    complexity) echo "xenon cyclomatic complexity (max ${XENON_MAX})" ;;
    spelling)   echo "codespell typos" ;;
    markdown)   echo "markdownlint on *.md" ;;
    yaml)       echo "yamllint on *.yml/*.yaml" ;;
    docker)     echo "hadolint on Dockerfiles" ;;
    ci)         echo "actionlint on GitHub workflows" ;;
    hygiene)    echo "conflict markers, debugger leftovers, huge files, .env files" ;;
    tests)      echo "tests with branch coverage >= ${COVERAGE_MIN}%" ;;
    *)          echo "" ;;
  esac
}

selected() {
  local n="$1"
  if [[ -n "$ONLY" ]]; then
    case "$ONLY" in *",$n,"*) ;; *) return 1 ;; esac
  fi
  case ",${SKIP:-}," in *",$n,"*) return 1 ;; esac
  if [[ "$FAST" -eq 1 ]]; then
    case ",${FAST_SKIP}," in *",$n,"*) return 1 ;; esac
  fi
  return 0
}

venv_bin() { # resolve a binary: target venv first, then PATH
  if [[ -x "./.venv/bin/$1" ]]; then printf '%s' "./.venv/bin/$1"; return 0; fi
  if have "$1"; then printf '%s' "$1"; return 0; fi
  return 1
}

# run_uvx <python-package> <executable> [args...]
# Installed (target venv or PATH) -> uvx -> skip (exit 200).
run_uvx() {
  local pkg="$1" exe="$2" found; shift 2
  if found=$(venv_bin "$exe"); then
    "$found" "$@"; return $?
  fi
  if [[ "$OFFLINE" -eq 0 ]] && have uvx; then
    uvx --from "$pkg" "$exe" "$@"; return $?
  fi
  echo "SKIP: $exe is not installed (uvx unavailable or --offline)" >&2
  return 200
}

# run_npx <package> [args...]
run_npx() {
  local pkg="$1" exe; shift
  if exe=$(venv_bin "$pkg"); then
    "$exe" "$@"; return $?
  fi
  if [[ "$OFFLINE" -eq 0 ]] && have npx; then
    npx -y "$pkg" "$@"; return $?
  fi
  echo "SKIP: $pkg is not installed (npx unavailable or --offline)" >&2
  return 200
}

# ensure_bin <name> — resolve a Go/Rust binary, bootstrapping pinned releases
# into TOOL_CACHE on Linux when online. Prints the executable path; exit 200 if
# unavailable.
ensure_bin() {
  local name="$1" found os arch tmp url tag
  if found=$(venv_bin "$name"); then printf '%s' "$found"; return 0; fi
  if [[ -x "$TOOL_CACHE/$name" ]]; then printf '%s' "$TOOL_CACHE/$name"; return 0; fi
  if [[ "$OFFLINE" -eq 1 ]]; then
    echo "SKIP: $name is not installed (--offline)" >&2
    return 200
  fi
  if ! have curl; then
    echo "SKIP: $name is not installed and curl is unavailable to fetch it" >&2
    return 200
  fi

  os=$(uname -s)
  arch=$(uname -m)
  if [[ "$os" != "Linux" ]]; then
    echo "SKIP: $name is not installed (auto-download supports Linux only)" >&2
    return 200
  fi
  case "$arch" in
    x86_64|amd64) arch="x86_64" ;;
    aarch64|arm64) arch="arm64" ;;
    *) echo "SKIP: $name is not installed (unsupported architecture: $arch)" >&2; return 200 ;;
  esac

  mkdir -p "$TOOL_CACHE" "$WORK_DIR"
  tmp=$(mktemp -d "$WORK_DIR/bin.XXXXXX")
  case "$name" in
    gitleaks)
      tag="x64"; [[ "$arch" == "arm64" ]] && tag="arm64"
      url="https://github.com/gitleaks/gitleaks/releases/download/v${GITLEAKS_VERSION}/gitleaks_${GITLEAKS_VERSION}_linux_${tag}.tar.gz"
      if ! curl -fsSL --retry 2 -o "$tmp/tool.tgz" "$url" >&2; then
        rm -rf "$tmp"; echo "SKIP: could not download $name $GITLEAKS_VERSION" >&2; return 200
      fi
      if ! tar -xzf "$tmp/tool.tgz" -C "$tmp" gitleaks >&2; then
        rm -rf "$tmp"; echo "SKIP: could not extract $name" >&2; return 200
      fi
      install -m 0755 "$tmp/gitleaks" "$TOOL_CACHE/gitleaks" || { rm -rf "$tmp"; return 200; }
      ;;
    hadolint)
      tag="x86_64"; [[ "$arch" == "arm64" ]] && tag="arm64"
      url="https://github.com/hadolint/hadolint/releases/download/v${HADOLINT_VERSION}/hadolint-linux-${tag}"
      if ! curl -fsSL --retry 2 -o "$tmp/hadolint" "$url" >&2; then
        rm -rf "$tmp"; echo "SKIP: could not download $name $HADOLINT_VERSION" >&2; return 200
      fi
      chmod 0755 "$tmp/hadolint"
      install -m 0755 "$tmp/hadolint" "$TOOL_CACHE/hadolint" || { rm -rf "$tmp"; return 200; }
      ;;
    actionlint)
      tag="amd64"; [[ "$arch" == "arm64" ]] && tag="arm64"
      url="https://github.com/rhysd/actionlint/releases/download/v${ACTIONLINT_VERSION}/actionlint_${ACTIONLINT_VERSION}_linux_${tag}.tar.gz"
      if ! curl -fsSL --retry 2 -o "$tmp/tool.tgz" "$url" >&2; then
        rm -rf "$tmp"; echo "SKIP: could not download $name $ACTIONLINT_VERSION" >&2; return 200
      fi
      if ! tar -xzf "$tmp/tool.tgz" -C "$tmp" actionlint >&2; then
        rm -rf "$tmp"; echo "SKIP: could not extract $name" >&2; return 200
      fi
      install -m 0755 "$tmp/actionlint" "$TOOL_CACHE/actionlint" || { rm -rf "$tmp"; return 200; }
      ;;
    *)
      rm -rf "$tmp"; return 200 ;;
  esac
  rm -rf "$tmp"
  printf '%s' "$TOOL_CACHE/$name"
}

# ── file discovery ────────────────────────────────────────────────────────

collect_files() {
  local f
  cd "$TARGET_DIR" || return 1
  local prune=( -path ./.git -o -path ./.venv -o -path ./node_modules -o -path ./build -o -path ./dist )
  while IFS= read -r -d '' f; do SH_FILES+=("$f"); done < <(
    find . \( "${prune[@]}" \) -prune -o -type f -name '*.sh' -print0)
  while IFS= read -r -d '' f; do PY_FILES+=("$f"); done < <(
    find . \( "${prune[@]}" \) -prune -o -type f -name '*.py' -print0)
  while IFS= read -r -d '' f; do MD_FILES+=("$f"); done < <(
    find . \( "${prune[@]}" \) -prune -o -type f -name '*.md' -print0)
  while IFS= read -r -d '' f; do YAML_FILES+=("$f"); done < <(
    find . \( "${prune[@]}" \) -prune -o -type f \( -name '*.yml' -o -name '*.yaml' \) -print0)
  while IFS= read -r -d '' f; do DOCKER_FILES+=("$f"); done < <(
    find . \( "${prune[@]}" \) -prune -o -type f \( -name 'Dockerfile' -o -name 'Dockerfile.*' -o -name '*.Dockerfile' \) -print0)
  if [[ -d .github/workflows ]]; then
    while IFS= read -r -d '' f; do CI_FILES+=("$f"); done < <(
      find .github/workflows -type f \( -name '*.yml' -o -name '*.yaml' \) -print0)
  fi
}

# ── checks ────────────────────────────────────────────────────────────────
# Each check runs with cwd = TARGET_DIR. Exit 0 = pass, 1 = fail, 200 = skip.

check_format() {
  run_uvx ruff ruff --version
  run_uvx ruff ruff format --check --diff --no-cache .
}

check_syntax() {
  local f rc=0
  bash --version | head -n 1
  "$PY" --version
  if [[ ${#SH_FILES[@]} -gt 0 ]]; then
    for f in "${SH_FILES[@]}"; do
      bash -n "$f" || rc=1
    done
  fi
  if [[ ${#PY_FILES[@]} -gt 0 ]]; then
    printf '%s\0' "${PY_FILES[@]}" | "$PY" -B -c '
import pathlib, sys
bad = 0
for raw in sys.stdin.buffer.read().split(b"\0"):
    if not raw:
        continue
    p = pathlib.Path(raw.decode())
    try:
        compile(p.read_bytes(), str(p), "exec")
    except SyntaxError as e:
        bad = 1
        print(f"{p}:{e.lineno}: {e.msg}")
sys.exit(1 if bad else 0)
' || rc=1
  fi
  return "$rc"
}

check_shell() {
  [[ ${#SH_FILES[@]} -gt 0 ]] || { echo "no shell scripts found"; return 200; }
  local rc=0 r ran=0
  run_uvx shellcheck-py shellcheck --version | head -n 2 || true
  r=0; run_uvx shellcheck-py shellcheck "${SH_FILES[@]}" || r=$?
  if [[ $r -ne 200 ]]; then ran=1; [[ $r -ne 0 ]] && rc=$r; fi
  r=0; run_uvx shfmt-py shfmt -d "${SH_FILES[@]}" || r=$?
  if [[ $r -ne 200 ]]; then ran=1; [[ $r -ne 0 ]] && rc=$r; fi
  [[ $ran -eq 1 ]] || return 200
  return "$rc"
}

check_lint() {
  run_uvx ruff ruff --version
  run_uvx ruff ruff check --no-cache --output-format concise .
}

check_types() {
  [[ ${#PY_FILES[@]} -gt 0 ]] || { echo "no Python files found"; return 200; }
  run_uvx pyright pyright --version
  run_uvx pyright pyright --pythonpath "$PY" .
}

check_deadcode() {
  local out rc=0
  out=$(run_uvx vulture vulture --min-confidence "$VULTURE_CONF" \
    --exclude .venv,.git,node_modules,build,dist . 2>&1) || rc=$?
  if [[ "$rc" -eq 200 ]]; then printf '%s\n' "$out"; return 200; fi
  if [[ "$rc" -ne 0 ]]; then printf '%s\n' "$out"; return "$rc"; fi
  if [[ -n "$out" ]]; then
    printf '%s\n' "$out"
    echo "✗ vulture found unused code (adjust GUARD_VULTURE_CONF or add a whitelist file)"
    return 1
  fi
}

check_security() {
  run_uvx bandit bandit --version | head -n 1 || true
  run_uvx bandit bandit -q -r . -x ./.venv,./.git,./node_modules,./build,./dist
}

check_sast() {
  [[ -f "$SEMGREP_LOCAL_RULES" ]] || { echo "missing local semgrep rules: $SEMGREP_LOCAL_RULES"; return 1; }
  local r=0
  run_uvx semgrep semgrep --version || true
  local args=(--metrics=off --error --quiet --disable-version-check
    --exclude .venv --exclude node_modules --exclude .git --exclude build --exclude dist
    --config "$SEMGREP_LOCAL_RULES")
  if [[ "$OFFLINE" -eq 0 && "$SEMGREP_REGISTRY" -eq 1 ]]; then
    local cfg="${GUARD_SEMGREP_CONFIGS:-p/python}"
    local saved_ifs="$IFS" c
    IFS=','
    for c in $cfg; do
      [[ -n "$c" ]] && args+=(--config "$c")
    done
    IFS="$saved_ifs"
  fi
  args+=(.)
  SEMGREP_SEND_METRICS=off run_uvx semgrep semgrep "${args[@]}" || r=$?
  return "$r"
}

check_secrets() {
  local rc=0 r ran=0 tmp_json="$WORK_DIR/detect-secrets.json"
  local files=()
  rm -f "$tmp_json"

  while IFS= read -r -d '' f; do files+=("$f"); done < <(
    find . \( -path ./.git -o -path ./.venv -o -path ./node_modules -o -path ./build -o -path ./dist \) -prune \
      -o -type f -print0)

  # detect-secrets: baseline hook when baseline exists, else working-tree scan.
  if [[ -f .secrets.baseline ]]; then
    if [[ ${#files[@]} -gt 0 ]]; then
      echo "detect-secrets: using .secrets.baseline"
      r=0
      run_uvx detect-secrets detect-secrets-hook --baseline .secrets.baseline "${files[@]}" || r=$?
      if [[ $r -ne 200 ]]; then ran=1; [[ $r -ne 0 ]] && rc=$r; fi
    fi
  else
    echo "no .secrets.baseline — running detect-secrets working-tree scan"
    r=0
    run_uvx detect-secrets detect-secrets scan --all-files \
      --exclude-files '(^|/)(\.git|\.venv|node_modules|build|dist)/' . >"$tmp_json" || r=$?
    if [[ $r -ne 200 ]]; then
      ran=1
      if [[ ! -s "$tmp_json" ]]; then
        echo "detect-secrets: produced no output (exit $r)"
        [[ $r -ne 0 ]] && rc=$r
      else
        local drc=0
        "$PY" -B - "$tmp_json" <<'PYEOF' || drc=$?
import json, sys

try:
    with open(sys.argv[1]) as fh:
        data = json.load(fh)
except Exception as exc:  # noqa: BLE001
    print(f"detect-secrets: cannot parse output: {exc}")
    sys.exit(2)

results = data.get("results") or {}
count = 0
for path in sorted(results):
    for item in results[path]:
        count += 1
        print(f"{path}:{item.get('line_number', '?')}: {item.get('type', 'secret')} (detect-secrets)")
if count:
    print(f"detect-secrets: {count} potential secret(s) found")
    sys.exit(1)
print("detect-secrets: no findings")
PYEOF
        [[ $drc -ne 0 ]] && rc=$drc
      fi
    fi
  fi

  # gitleaks: always working-tree scan; avoids the git-history delay by default.
  r=0
  local gl=""
  gl=$(ensure_bin gitleaks) || r=$?
  if [[ $r -eq 200 || -z "$gl" ]]; then
    echo "gitleaks: not installed (skipped)"
  else
    ran=1
    echo "gitleaks: $("$gl" version)"
    local grc=0 glcfg="" gargs=(dir . --redact --no-banner --no-color -v)
    if [[ ! -f .gitleaks.toml ]]; then
      # Ignore common dependency/vendor dirs unless the project supplies its
      # own gitleaks config.
      glcfg="$WORK_DIR/gitleaks.toml"
      cat >"$glcfg" <<'TOMLEOF'
title = "guard-my-code"
[extend]
useDefault = true
[allowlist]
paths = [
  '''(^|/)\.git/''',
  '''(^|/)\.venv/''',
  '''(^|/)node_modules/''',
  '''(^|/)build/''',
  '''(^|/)dist/''',
]
TOMLEOF
      gargs+=(--config "$glcfg")
    fi
    "$gl" "${gargs[@]}" || grc=$?
    [[ $grc -ne 0 ]] && rc=$grc
  fi

  [[ $ran -eq 1 ]] || { echo "SKIP: neither detect-secrets nor gitleaks is available"; return 200; }
  return "$rc"
}

check_deps() {
  [[ -f pyproject.toml ]] || { echo "no pyproject.toml"; return 200; }
  run_uvx deptry deptry --version
  run_uvx deptry deptry --no-ansi .
}

check_cve() {
  [[ "$OFFLINE" -eq 0 ]] || { echo "SKIP: offline mode (CVE lookup needs network)"; return 200; }

  local json req rc=0 now audit_args=()
  run_uvx pip-audit pip-audit --version || true
  json=$(mktemp)
  # When every requirement is pinned (e.g. a lock file or pinned
  # requirements.txt), audit it directly without invoking pip's resolver.
  # This is much faster and still checks every pinned package.
  requirements_pinned() {
    "$PY" -B -c '
import pathlib, re, sys
path = pathlib.Path(sys.argv[1])
if not path.is_file():
    sys.exit(1)
pinned = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*(\[[^\]]+\])?==[^=].*$")
for raw in path.read_text().splitlines():
    line = raw.split("#", 1)[0].strip()
    if not line:
        continue
    if not pinned.match(line):
        sys.exit(1)
sys.exit(0)
' "$1"
  }
  if [[ -f pyproject.toml ]] && have uv && [[ -f uv.lock ]]; then
    req=$(mktemp)
    if uv export --no-hashes --no-emit-project -o "$req" >/dev/null 2>&1; then
      if requirements_pinned "$req"; then audit_args=(--disable-pip --no-deps); fi
      run_uvx pip-audit pip-audit -f json "${audit_args[@]}" -r "$req" >"$json" || rc=$?
      rm -f "$req"
    else
      rm -f "$req"
      run_uvx pip-audit pip-audit -f json . >"$json" || rc=$?
    fi
  elif [[ -f requirements.txt ]]; then
    if requirements_pinned requirements.txt; then audit_args=(--disable-pip --no-deps); fi
    run_uvx pip-audit pip-audit -f json "${audit_args[@]}" -r requirements.txt >"$json" || rc=$?
  else
    run_uvx pip-audit pip-audit -f json . >"$json" || rc=$?
  fi

  if [[ "$rc" -eq 200 ]]; then rm -f "$json"; return 200; fi
  if [[ ! -s "$json" ]]; then
    echo "pip-audit produced no JSON (rc=$rc)"
    rm -f "$json"
    return 1
  fi

  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  local prc=0
  "$PY" -B - "$json" "$CVE_STATE" "$CVE_WAIVERS" "$now" <<'PYEOF' || prc=$?
import json, os, sys

audit_path, state_path, waiver_path, now = sys.argv[1:5]
report_path = os.path.join(os.path.dirname(state_path) or ".", "cve-report.md")


def load(path, default):
    try:
        with open(path) as fh:
            return json.load(fh)
    except FileNotFoundError:
        return default
    except Exception as exc:  # corrupt file should not hide findings
        print(f"warning: cannot parse {path}: {exc}")
        return default


deps = (load(audit_path, {}) or {}).get("dependencies") or []

current = {}
for dep in deps:
    pkg = dep.get("name") or "?"
    version = dep.get("version") or "?"
    for vuln in dep.get("vulns") or []:
        vid = vuln.get("id") or "UNKNOWN"
        current[(pkg, vid)] = {
            "package": pkg,
            "version": version,
            "id": vid,
            "aliases": vuln.get("aliases") or [],
            "fix_versions": vuln.get("fix_versions") or [],
        }

state = load(state_path, {})
entries = state.setdefault("entries", {})

waiver_data = load(waiver_path, {"waivers": []})
waivers = [w for w in waiver_data.get("waivers") or [] if w.get("id")]


def find_waiver(pkg, vid, aliases):
    ids = {vid, *aliases}
    for w in waivers:
        if w["id"] in ids and w.get("package") in (None, "", pkg):
            return w
    return None


def key(pkg, vid):
    return f"{pkg}@{vid}"


new, reopened, still_open, waived, expired, resolved = [], [], [], [], [], []
current_keys = set()

for (pkg, vid), rec in sorted(current.items()):
    k = key(pkg, vid)
    current_keys.add(k)
    entry = entries.get(k)
    is_new = entry is None
    was_resolved = entry is not None and entry.get("status") == "resolved"
    if entry is None:
        entry = {"package": pkg, "id": vid, "first_seen": now}
        entries[k] = entry
    entry.update(
        {
            "version": rec["version"],
            "aliases": rec["aliases"],
            "fix_versions": rec["fix_versions"],
            "last_seen": now,
        }
    )
    w = find_waiver(pkg, vid, rec["aliases"])
    expires = (w or {}).get("expires")
    if w and expires and expires < now[:10]:
        entry["status"] = "waiver-expired"
        expired.append((entry, w))
    elif w:
        entry["status"] = "waived"
        waived.append((entry, w))
    else:
        entry["status"] = "open"
        if is_new:
            new.append(entry)
        elif was_resolved:
            entry["reopened_at"] = now
            reopened.append(entry)
        else:
            still_open.append(entry)

for k, entry in entries.items():
    if k not in current_keys and entry.get("status") in ("open", "waived"):
        entry["status"] = "resolved"
        entry["resolved_at"] = now
        resolved.append(entry)

state["version"] = 1
state["generated"] = now
os.makedirs(os.path.dirname(state_path) or ".", exist_ok=True)
with open(state_path, "w") as fh:
    json.dump(state, fh, indent=2, sort_keys=True)
    fh.write("\n")

waiver_created = False
if not os.path.exists(waiver_path):
    os.makedirs(os.path.dirname(waiver_path) or ".", exist_ok=True)
    with open(waiver_path, "w") as fh:
        json.dump({"waivers": []}, fh, indent=2)
        fh.write("\n")
    waiver_created = True


def show(tag, entry):
    fix = ", ".join(entry.get("fix_versions") or []) or "-"
    aliases = ", ".join(a for a in entry.get("aliases") or [] if a != entry["id"])
    extra = f"  ({aliases})" if aliases else ""
    print(
        f"  {tag:<9} {entry['package']:<26} {entry['id']:<22} "
        f"{entry.get('version', '?'):<12} fix: {fix}{extra}"
    )


print(f"CVE tracker — {now}")
print(f"  state: {state_path}")
if waiver_created:
    print(f"  created empty waiver file: {waiver_path}")

if new:
    print("\n  NEW (first seen this run):")
    for e in new:
        show("NEW", e)
if reopened:
    print("\n  REOPENED (came back after being resolved):")
    for e in reopened:
        show("REOPENED", e)
if still_open:
    print("\n  STILL OPEN:")
    for e in still_open:
        show("OPEN", e)
if expired:
    print("\n  EXPIRED WAIVERS (re-review required):")
    for e, w in expired:
        show("EXPIRED", e)
        print(f"            waiver: {w.get('reason', '?')} (expired {w.get('expires')})")
if waived:
    print("\n  WAIVED (accepted risk):")
    for e, w in waived:
        show("WAIVED", e)
        expiry = f", expires {w['expires']}" if w.get("expires") else ""
        print(f"            waiver: {w.get('reason', '?')}{expiry}")
if resolved:
    print("\n  RESOLVED since last run:")
    for e in resolved:
        show("RESOLVED", e)
if not (new or reopened or still_open or expired or waived or resolved):
    print("\n  ✔ no known vulnerabilities")

lines = ["# CVE tracker", "", f"Generated: {now}", ""]
lines.append("| Status | Package | ID | Version | Fixed in | First seen |")
lines.append("|---|---|---|---|---|---|")
groups = (
    ("NEW", new),
    ("REOPENED", reopened),
    ("OPEN", still_open),
    ("EXPIRED", [e for e, _ in expired]),
    ("WAIVED", [e for e, _ in waived]),
    ("RESOLVED", resolved),
)
for tag, items in groups:
    for e in items:
        fix = ", ".join(e.get("fix_versions") or []) or "-"
        lines.append(
            f"| {tag} | {e['package']} | {e['id']} | {e.get('version', '?')} "
            f"| {fix} | {e.get('first_seen', '-')} |"
        )
os.makedirs(os.path.dirname(report_path) or ".", exist_ok=True)
with open(report_path, "w") as fh:
    fh.write("\n".join(lines) + "\n")

blocking = new or reopened or still_open or expired
if blocking:
    print(f"\n  report: {report_path}")
    print(f"  to accept a risk, add to {waiver_path}:")
    print('    {"id": "CVE-...", "package": "...", "reason": "...", "expires": "YYYY-MM-DD"}')
sys.exit(1 if blocking else 0)
PYEOF
  rm -f "$json"
  return "$prc"
}

check_lockfile() {
  [[ -f pyproject.toml ]] || { echo "no pyproject.toml"; return 200; }
  [[ -f uv.lock ]] || { echo "SKIP: no uv.lock (not a uv-managed project)"; return 200; }
  have uv || { echo "SKIP: uv is not installed"; return 200; }
  uv --version
  uv lock --check
}

check_complexity() {
  [[ ${#PY_FILES[@]} -gt 0 ]] || { echo "no Python files found"; return 200; }
  run_uvx xenon xenon --version
  run_uvx xenon xenon --max-absolute "$XENON_MAX" --exclude ".venv,node_modules,build,dist" .
}

check_spelling() {
  run_uvx codespell codespell --version
  run_uvx codespell codespell --skip=".git,.venv,node_modules,build,dist,uv.lock,*.lock" .
}

check_markdown() {
  [[ ${#MD_FILES[@]} -gt 0 ]] || { echo "no markdown files found"; return 200; }
  run_npx markdownlint-cli2 markdownlint-cli2 "**/*.md" "#node_modules" "#.venv" "#build" "#dist"
}

check_yaml() {
  [[ ${#YAML_FILES[@]} -gt 0 ]] || { echo "no YAML files found"; return 200; }
  run_uvx yamllint yamllint --version
  run_uvx yamllint yamllint -f parsable "${YAML_FILES[@]}"
}

check_docker() {
  [[ ${#DOCKER_FILES[@]} -gt 0 ]] || { echo "no Dockerfiles found"; return 200; }
  local r=0 hl=""
  hl=$(ensure_bin hadolint) || r=$?
  if [[ $r -eq 200 || -z "$hl" ]]; then echo "SKIP: hadolint is not installed"; return 200; fi
  "$hl" --version
  "$hl" "${DOCKER_FILES[@]}"
}

check_ci() {
  [[ ${#CI_FILES[@]} -gt 0 ]] || { echo "no workflow files found"; return 200; }
  local r=0 al=""
  al=$(ensure_bin actionlint) || r=$?
  if [[ $r -eq 200 || -z "$al" ]]; then echo "SKIP: actionlint is not installed"; return 200; fi
  "$al" --version
  "$al" "${CI_FILES[@]}"
}

check_hygiene() {
  local rc=0 files dbg big envs
  local prune=( -path ./.git -o -path ./.venv -o -path ./node_modules -o -path ./build -o -path ./dist )

  files=$(grep -rlIE --exclude-dir=.git --exclude-dir=.venv --exclude-dir=node_modules \
    --exclude-dir=build --exclude-dir=dist '^(<<<<<<< |>>>>>>> )' . 2>/dev/null || true)
  if [[ -n "$files" ]]; then
    echo "✗ merge-conflict markers in:"; printf '%s\n' "$files" | sed 's/^/    /'; rc=1
  fi

  dbg=$(grep -rnE --include='*.py' --exclude-dir=.git --exclude-dir=.venv \
    --exclude-dir=node_modules --exclude-dir=build --exclude-dir=dist \
    'breakpoint\(\)|pdb\.set_trace\(\)|import pdb' . 2>/dev/null || true)
  if [[ -n "$dbg" ]]; then
    echo "✗ debugger leftovers:"; printf '%s\n' "$dbg" | sed 's/^/    /'; rc=1
  fi

  big=$(find . \( "${prune[@]}" \) -prune -o -type f -size +5M -print 2>/dev/null || true)
  if [[ -n "$big" ]]; then
    echo "✗ files larger than 5 MB:"; printf '%s\n' "$big" | sed 's/^/    /'; rc=1
  fi

  envs=$(find . \( "${prune[@]}" \) -prune -o -type f \
    \( -name '.env' -o -name '.env.*' \) \
    ! -name '.env.example' ! -name '.env.sample' ! -name '.env.template' -print 2>/dev/null || true)
  if [[ -n "$envs" ]]; then
    echo "✗ environment files present (remove or ignore before committing):"
    printf '%s\n' "$envs" | sed 's/^/    /'; rc=1
  fi

  [[ $rc -eq 0 ]] && echo "✔ no obvious hygiene issues"
  return $rc
}

check_tests() {
  [[ -d tests ]] || { echo "no tests/ directory"; return 200; }
  local cov_dir="$WORK_DIR/coverage" html_dir="$OUT_DIR/coverage-html" r rc=0
  mkdir -p "$cov_dir"
  rm -f "$cov_dir"/.coverage*
  export COVERAGE_FILE="$cov_dir/.coverage"

  local cov=()
  if "$PY" -c 'import coverage, pytest' >/dev/null 2>&1; then
    cov=("$PY" -m coverage)
  elif [[ "$OFFLINE" -eq 0 ]] && have uvx; then
    cov=(uvx --from coverage --with pytest coverage)
  else
    echo "SKIP: coverage/pytest is not installed"
    return 200
  fi
  "${cov[@]}" --version

  if [[ -n "${GUARD_TEST_CMD:-}" ]]; then
    echo "+ $GUARD_TEST_CMD"
    r=0; bash -c "$GUARD_TEST_CMD" || r=$?
  else
    r=0
    "${cov[@]}" run --branch -p -m pytest -q -p no:cacheprovider || r=$?
  fi
  if [[ $r -ne 0 ]]; then
    echo "tests failed (exit $r)"
    return "$r"
  fi
  if [[ ! -f "$COVERAGE_FILE" ]] && ! compgen -G "$cov_dir/.coverage.*" >/dev/null; then
    echo "no coverage data was produced"
    return 1
  fi
  "${cov[@]}" combine || rc=$?
  local crc=0
  "${cov[@]}" report --fail-under="$COVERAGE_MIN" || crc=$?
  [[ $crc -ne 0 ]] && rc=$crc
  rm -rf "$html_dir"
  local hrc=0
  "${cov[@]}" html -d "$html_dir" || hrc=$?
  [[ $hrc -ne 0 && $rc -eq 0 ]] && rc=$hrc
  return "$rc"
}

# finding_of <check> — extract concise, actionable finding lines from a check
# log for summaries and CI annotations (empty on pass / no parsable finding).
finding_of() {
  local name="$1" log="$LOG_DIR/$1.log" raw="" max_lines="${GUARD_MAX_FINDINGS:-8}"
  [[ -r "$log" ]] || return 0

  case "$name" in
    format)
      raw=$(grep -E '^(Would reformat:|(---|\+\+\+) .*\.py$|[0-9]+ files? would be reformatted)' "$log" 2>/dev/null \
        | grep -v '^+++ ' | sed 's/^--- /would reformat: /' || true) ;;
    syntax)
      raw=$(grep -Ei 'invalid syntax|IndentationError|TabError|syntax error|unexpected end of file|unexpected EOF|unclosed delimiter' "$log" 2>/dev/null || true) ;;
    shell)
      raw=$(awk '
        /^In .* line [0-9]+:$/ {
          loc = $0; sub(/^In /, "", loc); sub(/ line /, ":", loc); sub(/:$/, "", loc); next
        }
        /SC[0-9]{4} \(/ {
          if (match($0, /SC[0-9]{4}/)) {
            msg = substr($0, RSTART)
            print (loc == "" ? msg : loc ": " msg)
          }
          next
        }
        /^diff / {
          p = $2; sub(/\.orig$/, "", p)
          print p ": needs shfmt formatting"
        }
      ' "$log" 2>/dev/null || true) ;;
    lint)
      raw=$(grep -E '^[^[:space:]].*:[0-9]+:[0-9]+: ' "$log" 2>/dev/null || true) ;;
    types)
      raw=$(grep -E ' - error: |^[0-9]+ errors?, [0-9]+ warnings?' "$log" 2>/dev/null \
        | sed -E 's/^[[:space:]]+//' || true) ;;
    deadcode)
      raw=$(grep -E '^[^[:space:]].*:[0-9]+: ' "$log" 2>/dev/null || true) ;;
    security)
      raw=$(awk '
        /^>> Issue: / { issue = $0; sub(/^>> Issue: /, "", issue); next }
        /^   Location: / {
          loc = $0; sub(/^   Location: /, "", loc)
          print (issue == "" ? loc : loc ": " issue); issue = ""; next
        }
      ' "$log" 2>/dev/null || true) ;;
    sast)
      raw=$(awk '
        /^[[:space:]]*[^[:space:]].*\.(py|pyi|js|jsx|ts|tsx|rs|go|rb|java|php)$/ {
          file = $0; sub(/^[[:space:]]+/, "", file); sub(/[[:space:]]+$/, "", file); next
        }
        /❯.*guard\./ {
          line = $0; sub(/^.*guard\./, "guard.", line); sub(/[[:space:]]+$/, "", line)
          print (file == "" ? "" : file ": ") line; next
        }
        /┆/ { line = $0; sub(/^[[:space:]]*/, "", line); print "  " line }
      ' "$log" 2>/dev/null || true) ;;
    secrets)
      raw=$(awk '
        /^Secret Type:/ {
          stype = $0; sub(/^Secret Type:[[:space:]]*/, "", stype); next
        }
        /^Location:/ {
          loc = $0; sub(/^Location:[[:space:]]*/, "", loc)
          if (stype != "") print loc ": " stype " (detect-secrets)"
          stype = ""; next
        }
        /\(detect-secrets\)$/ { print; next }
        /^detect-secrets: [0-9]+ potential/ { print; next }
        /^Finding:/ { finding = $0; sub(/^Finding:[[:space:]]*/, "", finding) }
        /^RuleID:/ { rule = $0; sub(/^RuleID:[[:space:]]*/, "", rule) }
        /^File:/ { gfile = $0; sub(/^File:[[:space:]]*/, "", gfile) }
        /^Line:/ { gline = $0; sub(/^Line:[[:space:]]*/, "", gline) }
        /^Fingerprint:/ { print gfile ":" gline ": " rule " (gitleaks) " finding }
      ' "$log" 2>/dev/null || true) ;;
    deps)
      raw=$(grep -E 'DEP[0-9]{3} |Found [0-9]+ dependency issue' "$log" 2>/dev/null || true) ;;
    cve)
      raw=$(awk '
        /^Found [0-9]+ known / { print }
        /^  (NEW|REOPENED|OPEN|EXPIRED)[[:space:]]{2,}[^[:space:]]/ { print }
      ' "$log" 2>/dev/null || true) ;;
    lockfile)
      raw=$(grep -E '^error:|^hint:' "$log" 2>/dev/null || true) ;;
    complexity)
      raw=$(grep -E 'ERROR:xenon|cyclomatic complexity|rank of' "$log" 2>/dev/null || true) ;;
    spelling)
      raw=$(grep -E '^[^[:space:]]+:[0-9]+: ' "$log" 2>/dev/null || true) ;;
    markdown)
      raw=$(grep -E '^[^[:space:]].*:[0-9]+(:[0-9]+)? (error|warning) ' "$log" 2>/dev/null || true) ;;
    yaml)
      raw=$(
        grep -E ':[0-9]+:[0-9]+: \[error\]' "$log" 2>/dev/null || true
        grep -E ':[0-9]+:[0-9]+: \[warning\]' "$log" 2>/dev/null || true
      ) ;;
    docker)
      raw=$(grep -E 'DL[0-9]{4}|[Dd]ockerfile:[0-9]+ ' "$log" 2>/dev/null || true) ;;
    ci)
      raw=$(grep -E '^[^[:space:]].*:[0-9]+:[0-9]+: ' "$log" 2>/dev/null || true) ;;
    hygiene)
      raw=$(grep -E '^✗|^[[:space:]]{4}[^[:space:]]' "$log" 2>/dev/null || true) ;;
    tests)
      raw=$(
        grep -E '^FAILED |^ERROR |^E   |^Coverage failure: |^tests failed \(exit |^=+ .*(failed|error)' "$log" 2>/dev/null || true
        awk '
          /^Name[[:space:]]+Stmts[[:space:]]+Miss/ { in_table = 1; next }
          in_table && /^TOTAL[[:space:]]/ { print; in_table = 0; next }
          in_table && /%$/ {
            pct = $NF; sub(/%$/, "", pct)
            if (pct + 0 < 100) print
          }
        ' "$log" 2>/dev/null || true
      ) ;;
  esac

  # Clean ANSI escapes, trailing spaces, blank lines and duplicates.
  raw=$(printf '%s\n' "$raw" | sed -E $'s/\x1b\\[[0-9;]*[A-Za-z]//g; s/[[:space:]]+$//' \
    | grep -v '^[[:space:]]*$' | awk '!seen[$0]++' || true)

  # Fallback: last few informative log lines so a failure is never blank.
  if [[ -z "$raw" ]]; then
    raw=$(grep -v '^[[:space:]]*$' "$log" 2>/dev/null | tail -n 3 \
      | sed -E $'s/\x1b\\[[0-9;]*[A-Za-z]//g' || true)
  fi

  if [[ -n "$raw" && -n "$TARGET_DIR" ]]; then
    raw="${raw//"$TARGET_DIR/"/}"
  fi
  [[ -n "$raw" ]] || return 0

  local total
  total=$(printf '%s\n' "$raw" | wc -l | tr -d ' ')
  if (( total > max_lines )); then
    printf '%s\n' "$raw" | head -n "$max_lines"
    printf '... (%d more finding(s) in %s)\n' "$((total - max_lines))" "$log"
  else
    printf '%s\n' "$raw"
  fi
}

# ── parallel runner ───────────────────────────────────────────────────────

run_check_bg() {
  local name="$1" log="$LOG_DIR/$1.log" rcfile="$LOG_DIR/$1.rc"
  local durfile="$LOG_DIR/$1.dur" start=$SECONDS rc=0 dur
  set +e
  ( cd "$TARGET_DIR" && "check_$name" ) >"$log" 2>&1
  rc=$?
  dur=$((SECONDS - start))
  printf '%s\n' "$rc" > "$rcfile"
  printf '%s\n' "$dur" > "$durfile"
  exit 0
}

emit_result() {
  local name="$1" desc log rc dur status note
  desc=$(desc_of "$name")
  log="$LOG_DIR/$name.log"
  rc=$(cat "$LOG_DIR/$name.rc")
  dur=$(cat "$LOG_DIR/$name.dur")

  printf '\n%s▸ %s%s %s(%s)%s\n' "$C_BOLD$C_CYAN" "$name" "$C_RESET" "$C_DIM" "$desc" "$C_RESET"
  if [[ -s "$log" ]]; then cat "$log"; fi

  case $rc in
    0) status=pass; PASS_N=$((PASS_N + 1))
       printf '%s✔ %s%s %s(%ss)%s\n' "$C_GREEN" "$name" "$C_RESET" "$C_DIM" "$dur" "$C_RESET" ;;
    200) status=skip
       note=$(grep -v '^[[:space:]]*$' "$log" | tail -n 1 || true)
       [[ -n "$note" ]] || note="skipped"
       if [[ "$STRICT" -eq 1 ]]; then
         status=fail; FAIL_N=$((FAIL_N + 1))
         printf '%s✗ %s%s — skipped but --strict is on: %s\n' "$C_RED" "$name" "$C_RESET" "$note"
       else
         SKIP_N=$((SKIP_N + 1))
         printf '%s⏭ %s%s %s%s%s\n' "$C_YELLOW" "$name" "$C_RESET" "$C_DIM" "$note" "$C_RESET"
       fi ;;
    *) status=fail; FAIL_N=$((FAIL_N + 1))
       local hint first
       hint=$(finding_of "$name" || true)
       if [[ -n "$hint" ]]; then
         first="${hint%%$'\n'*}"
         printf '%s✗ %s%s — %s\n' "$C_RED" "$name" "$C_RESET" "$first"
         printf '  %slog: %s%s\n' "$C_DIM" "$LOG_DIR/$name.log" "$C_RESET"
       else
         printf '%s✗ %s%s — see %s\n' "$C_RED" "$name" "$C_RESET" "$LOG_DIR/$name.log"
       fi ;;
  esac

  {
    printf '\n==================== [%s] %s ====================\n' "$status" "$name"
    printf '# check: %s\n# description: %s\n# exit_code: %s\n# duration_s: %s\n' \
      "$name" "$desc" "$rc" "$dur"
    printf -- '---- output ----\n'
    cat "$log"
  } >> "$REPORT_FILE"

  RESULTS="${RESULTS}${status}|${name}|${rc}|${dur}|${desc}"$'\n'
  printf '%s\t%s\t%s\t%s\t%s\n' "$status" "$name" "$rc" "$dur" "$desc" >> "$RESULTS_FILE"
}

run_selected_checks() {
  local name
  local sel=()
  for name in "${CHECK_ORDER[@]}"; do
    selected "$name" && sel+=("$name")
  done
  [[ ${#sel[@]} -gt 0 ]] || die "no checks selected (see --list)"

  printf '%s🛡  guard-my-code%s — %s\n' "$C_BOLD" "$C_RESET" "$TARGET_DIR"
  printf '%s   checks: %d   parallel jobs: %s%s\n' "$C_DIM" "${#sel[@]}" "$JOBS" "$C_RESET"
  [[ "$FAST" -eq 1 ]] && printf '%s   fast mode: %s skipped%s\n' "$C_DIM" "$FAST_SKIP" "$C_RESET"

  rm -f "$LOG_DIR"/*.log "$LOG_DIR"/*.rc "$LOG_DIR"/*.dur
  for name in "${sel[@]}"; do
    while (( $(jobs -rp | wc -l) >= JOBS )); do
      wait -n || true
    done
    run_check_bg "$name" &
  done
  wait

  printf '\n%s── results ──────────────────────────────────────────────%s\n' "$C_BOLD" "$C_RESET"
  for name in "${sel[@]}"; do
    emit_result "$name"
  done
}

print_summary() {
  local status name rc dur desc color finding first note
  printf '\n%s── summary ──────────────────────────────────────────────%s\n' "$C_BOLD" "$C_RESET"

  # One-line findings for failed checks (consumed by CI annotations).
  : > "$FINDINGS_FILE"
  while IFS='|' read -r status name rc dur desc; do
    [[ "$status" == "fail" ]] || continue
    finding=$(finding_of "$name" || true)
    first="${finding%%$'\n'*}"
    if [[ "$name" == "cve" && "$finding" == *$'\n'* ]]; then
      local advisory
      advisory=$(printf '%s\n' "$finding" | grep -E '^  (NEW|REOPENED|OPEN|EXPIRED)[[:space:]]{2,}[^[:space:]]' | head -n 1 | tr -s ' ' || true)
      [[ -n "$advisory" ]] && first="$advisory"
    fi
    first="${first#"${first%%[![:space:]]*}"}"
    if [[ "$first" == *: && "$finding" == *$'\n'* ]]; then
      local detail
      detail=$(printf '%s\n' "$finding" | sed -n '2p')
      detail="${detail#"${detail%%[![:space:]]*}"}"
      if [[ -n "$detail" && "$detail" != "... ("* ]]; then first="$first $detail"; fi
    fi
    first="${first//$'\t'/ }"; first="${first//$'\r'/ }"
    [[ -n "$first" ]] || first="see logs/$name.log"
    printf '%s\t%s\n' "$name" "$first" >> "$FINDINGS_FILE"
  done <<EOF
$RESULTS
EOF

  {
    printf 'target: %s\n' "$TARGET_DIR"
    printf 'output: %s\n' "$OUT_DIR"
    printf 'passed: %d\nfailed: %d\nskipped: %d\n' "$PASS_N" "$FAIL_N" "$SKIP_N"
    printf '\n%-4s %-12s %6s  %s\n' "STATUS" "CHECK" "TIME" "DESCRIPTION"
    while IFS='|' read -r status name rc dur desc; do
      [[ -n "$status" ]] || continue
      printf '%-4s %-12s %5ss  %s\n' "$(printf '%s' "$status" | tr '[:lower:]' '[:upper:]')" "$name" "$dur" "$desc"
    done <<EOF
$RESULTS
EOF
    if [[ "$FAIL_N" -gt 0 ]]; then
      printf '\nfailed check findings:\n'
      while IFS='|' read -r status name rc dur desc; do
        [[ "$status" == "fail" ]] || continue
        finding=$(finding_of "$name" || true)
        [[ -n "$finding" ]] || finding="(no parsed finding; see $LOG_DIR/$name.log)"
        printf '\n[%s] %s\n' "$name" "$desc"
        printf '%s\n' "$finding" | sed 's/^/  /'
      done <<EOF
$RESULTS
EOF
    fi
    if [[ "$SKIP_N" -gt 0 ]]; then
      printf '\nskipped checks:\n'
      while IFS='|' read -r status name rc dur desc; do
        [[ "$status" == "skip" ]] || continue
        note=$(grep -v '^[[:space:]]*$' "$LOG_DIR/$name.log" 2>/dev/null | tail -n 1 || true)
        printf '  %-12s %s\n' "$name" "${note:-skipped}"
      done <<EOF
$RESULTS
EOF
    fi
    printf '\nlog files: %s\ncombined report: %s\n' "$LOG_DIR" "$REPORT_FILE"
  } > "$SUMMARY_FILE"

  # Markdown summary for GitHub Actions step summaries / PR comments.
  {
    printf '# guard-my-code report\n\n'
    printf -- "- **Target:** \`%s\`\n" "$TARGET_DIR"
    printf -- "- **Output:** \`%s\`\n" "$OUT_DIR"
    printf -- '- **Result:** %d failed, %d passed, %d skipped\n\n' "$FAIL_N" "$PASS_N" "$SKIP_N"
    printf '| Status | Check | Time | Description |\n|---|---|---|---|\n'
    while IFS='|' read -r status name rc dur desc; do
      [[ -n "$status" ]] || continue
      printf "| %s | \`%s\` | %ss | %s |\n" "$(printf '%s' "$status" | tr '[:lower:]' '[:upper:]')" "$name" "$dur" "$desc"
    done <<EOF
$RESULTS
EOF
    if [[ "$FAIL_N" -gt 0 ]]; then
      printf '\n## Failed check findings\n'
      while IFS='|' read -r status name rc dur desc; do
        [[ "$status" == "fail" ]] || continue
        finding=$(finding_of "$name" || true)
        [[ -n "$finding" ]] || finding="(no parsed finding; see logs/$name.log)"
        printf "\n### FAIL \`%s\` — %s\n\n\`\`\`\`\n%s\n\`\`\`\`\n" "$name" "$desc" "$finding"
      done <<EOF
$RESULTS
EOF
    fi
    if [[ "$SKIP_N" -gt 0 ]]; then
      printf '\n## Skipped checks\n\n'
      while IFS='|' read -r status name rc dur desc; do
        [[ "$status" == "skip" ]] || continue
        note=$(grep -v '^[[:space:]]*$' "$LOG_DIR/$name.log" 2>/dev/null | tail -n 1 || true)
        printf -- "- \`%s\`: %s\n" "$name" "${note:-skipped}"
      done <<EOF
$RESULTS
EOF
    fi
    printf '\nFull raw tool output is in report.txt and logs/<check>.log in the output directory.\n'
  } > "$SUMMARY_MD"

  # Console summary (colored), with the concrete finding under failed checks.
  while IFS='|' read -r status name rc dur desc; do
    [[ -n "$status" ]] || continue
    case "$status" in
      pass) color="$C_GREEN" ;;
      skip) color="$C_YELLOW" ;;
      *)    color="$C_RED" ;;
    esac
    printf '  %s%-4s%s %-12s %5ss  %s%s%s\n' \
      "$color" "$(printf '%s' "$status" | tr '[:lower:]' '[:upper:]')" \
      "$C_RESET" "$name" "$dur" "$C_DIM" "$desc" "$C_RESET"
    if [[ "$status" == "fail" ]]; then
      finding=$(finding_of "$name" || true)
      if [[ -n "$finding" ]]; then
        printf '%s\n' "$finding" | sed 's/^/        /'
      fi
    fi
  done <<EOF
$RESULTS
EOF
  printf '\n  %s%d passed%s  %s%d failed%s  %s%d skipped%s\n' \
    "$C_GREEN" "$PASS_N" "$C_RESET" "$C_RED" "$FAIL_N" "$C_RESET" "$C_YELLOW" "$SKIP_N" "$C_RESET"
  printf '  report: %s\n  summary: %s\n  logs: %s\n' "$REPORT_FILE" "$SUMMARY_FILE" "$LOG_DIR"

  {
    printf '\n\n==================== summary ====================\n'
    cat "$SUMMARY_FILE"
  } >> "$REPORT_FILE"
}

main() {
  local arg
  while [[ $# -gt 0 ]]; do
    arg="$1"
    case "$arg" in
      -o|--output) [[ $# -ge 2 ]] || die "$arg needs a value"; OUT_DIR="$2"; shift ;;
      --output=*)  OUT_DIR="${arg#*=}" ;;
      --fast)      FAST=1 ;;
      --offline)   OFFLINE=1 ;;
      --semgrep-registry) SEMGREP_REGISTRY=1 ;;
      --strict)    STRICT=1 ;;
      --no-color)  NO_COLOR=1 ;;
      --list)      LIST=1 ;;
      --only)      [[ $# -ge 2 ]] || die "--only needs a value"; ONLY=$(norm_list "$2"); shift ;;
      --only=*)    ONLY=$(norm_list "${arg#*=}") ;;
      --skip)      [[ $# -ge 2 ]] || die "--skip needs a value"; SKIP=$(norm_list "$2"); shift ;;
      --skip=*)    SKIP=$(norm_list "${arg#*=}") ;;
      -h|--help)   usage; exit 0 ;;
      -*)          die "unknown option: $arg (try --help)" ;;
      *)
        if [[ -z "$TARGET_DIR" ]]; then TARGET_DIR="$arg"
        elif [[ -z "$OUT_DIR" ]]; then OUT_DIR="$arg"
        else die "unexpected argument: $arg (try --help)"
        fi ;;
    esac
    shift
  done

  setup_colors

  if [[ "$LIST" -eq 1 ]]; then
    for arg in "${CHECK_ORDER[@]}"; do
      printf '  %-12s %s\n' "$arg" "$(desc_of "$arg")"
    done
    exit 0
  fi

  [[ -n "$TARGET_DIR" ]] || die "missing target directory (try --help)"
  [[ -d "$TARGET_DIR" ]] || die "target directory does not exist: $TARGET_DIR"
  TARGET_DIR="$(cd "$TARGET_DIR" && pwd)" || die "cannot enter target directory: $TARGET_DIR"

  if [[ -z "$OUT_DIR" ]]; then OUT_DIR="${TARGET_DIR%/}-guard-output"; fi
  mkdir -p "$OUT_DIR" || die "cannot create output directory: $OUT_DIR"
  OUT_DIR="$(cd "$OUT_DIR" && pwd)" || die "cannot enter output directory: $OUT_DIR"
  if [[ "$OUT_DIR/" == "$TARGET_DIR/"* ]]; then
    printf 'guard-my-code: note: output directory is inside target; generated files may be scanned.\n' >&2
  fi

  LOG_DIR="$OUT_DIR/logs"
  WORK_DIR="$OUT_DIR/work"
  CACHE_DIR="$OUT_DIR/.cache"
  REPORT_FILE="$OUT_DIR/report.txt"
  SUMMARY_FILE="$OUT_DIR/summary.txt"
  SUMMARY_MD="$OUT_DIR/summary.md"
  FINDINGS_FILE="$OUT_DIR/findings.tsv"
  RESULTS_FILE="$OUT_DIR/results.tsv"
  rm -rf "$LOG_DIR" "$WORK_DIR" "$CACHE_DIR" "$OUT_DIR/coverage-html"
  mkdir -p "$LOG_DIR" "$WORK_DIR" "$CACHE_DIR"
  : > "$REPORT_FILE"

  if [[ -z "${GUARD_CVE_STATE:-}" ]]; then CVE_STATE="$OUT_DIR/cve-state.json"
  else CVE_STATE="$GUARD_CVE_STATE"; fi
  if [[ -z "${GUARD_CVE_WAIVERS:-}" ]]; then
    if [[ -f "$TARGET_DIR/.guard/cve-waivers.json" ]]; then
      CVE_WAIVERS="$TARGET_DIR/.guard/cve-waivers.json"
    else
      CVE_WAIVERS="$OUT_DIR/cve-waivers.json"
    fi
  else
    CVE_WAIVERS="$GUARD_CVE_WAIVERS"
  fi

  if [[ -z "$PY" ]]; then
    if [[ -x "$TARGET_DIR/.venv/bin/python" ]]; then PY="$TARGET_DIR/.venv/bin/python"; else PY=python3; fi
  fi

  export PYTHONDONTWRITEBYTECODE=1
  export PYRIGHT_PYTHON_IGNORE_WARNINGS=1
  export PIP_DISABLE_PIP_VERSION_CHECK=1
  export PIP_NO_INPUT=1
  export RUFF_CACHE_DIR="$CACHE_DIR/ruff"
  export SEMGREP_SEND_METRICS=off
  export SEMGREP_ENABLE_VERSION_CHECK=0
  export COVERAGE_FILE="$WORK_DIR/coverage/.coverage"

  collect_files

  {
    printf 'guard-my-code — deterministic scan\n'
    printf 'target: %s\noutput: %s\nstarted_utc: %s\n' \
      "$TARGET_DIR" "$OUT_DIR" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf 'checks: %s\n' "${CHECK_ORDER[*]}"
  } >> "$REPORT_FILE"
  printf 'status\tcheck\texit\tduration_s\tdescription\n' > "$RESULTS_FILE"

  run_selected_checks
  print_summary

  [[ "$FAIL_N" -eq 0 ]]
}

main "$@"
