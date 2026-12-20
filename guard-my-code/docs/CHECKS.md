# Checks reference

Every check runs with the current directory set to the target folder.
Exit codes: `0` = pass, `1` = fail, `200` = skipped (missing files, missing
tool, or not applicable). A skipped check counts as a failure under `--strict`.

Checks run in parallel (`GUARD_JOBS`, default 4), but results, `report.txt`,
and `results.tsv` are always emitted in the fixed order shown below.

| # | Check | Tool(s) | What it flags | Skips when |
|---|---|---|---|---|
| 1 | `format` | `ruff format --check --diff --no-cache` | Python files that are not ruff-formatted. Read-only; never rewrites files. | Never (passes on non-Python trees) |
| 2 | `syntax` | `bash -n`, Python `compile()` | Bash syntax errors and Python `SyntaxError` | Never (passes if no scripts) |
| 3 | `shell` | `shellcheck`, `shfmt -d` | Shell lint findings plus formatting diffs | No `*.sh`/shell files |
| 4 | `lint` | `ruff check --no-cache` | Ruff lint rules (e.g. `F401` unused import) | Never |
| 5 | `types` | `pyright` | Static type errors | No Python files |
| 6 | `deadcode` | `vulture --min-confidence 80` | Unused imports/variables/functions (`GUARD_VULTURE_CONF`) | No Python files |
| 7 | `security` | `bandit -q -r .` | Insecure Python patterns (e.g. `B307` eval) | Never |
| 8 | `sast` | `semgrep` with `semgrep-rules.yml` (+ optional registry configs) | SQLi, command injection, weak hashes, insecure deserialization, disabled TLS verification, Flask SSTI/debug, JS eval/command injection | Never (fails if local rules are missing) |
| 9 | `secrets` | `detect-secrets`, `gitleaks dir` | Hardcoded credentials / high-entropy secrets. Uses `.secrets.baseline` when present, otherwise a working-tree scan. | Both tools unavailable |
| 10 | `deps` | `deptry --no-ansi` | Missing/unused/misplaced dependencies (`DEP001`, etc.) | No `pyproject.toml` |
| 11 | `cve` | `pip-audit` + built-in CVE tracker | Known vulnerable dependencies and new/reopened advisories since last scan; supports waivers | `--offline` |
| 12 | `lockfile` | `uv lock --check` | Lockfile out of sync with `pyproject.toml` | No `pyproject.toml` or no `uv.lock`, or `uv` missing |
| 13 | `complexity` | `xenon --max-absolute C` | Functions above the allowed cyclomatic complexity (`GUARD_XENON_MAX`) | No Python files |
| 14 | `spelling` | `codespell` | Common typos in source/docs | Never |
| 15 | `markdown` | `markdownlint-cli2` | Markdown lint findings (e.g. `MD025` multiple H1) | No `*.md` files |
| 16 | `yaml` | `yamllint -f parsable` | YAML lint findings (e.g. trailing spaces) | No YAML files |
| 17 | `docker` | `hadolint` | Dockerfile lint findings (e.g. `DL3007` latest tag) | No Dockerfiles, or binary unavailable |
| 18 | `ci` | `actionlint` | GitHub Actions workflow errors (expressions, matrix, syntax) | No `.github/workflows/*.y*ml`, or binary unavailable |
| 19 | `hygiene` | Shell checks | Merge-conflict markers, Python debugger leftovers (`breakpoint()`, `pdb`), files > 5 MB, committed `.env`/`.env.*` (except `.env.example`, `.env.sample`, `.env.template`) | Never |
| 20 | `tests` | `coverage run --branch -p -m pytest` then `coverage report --fail-under=100` | Test failures and branch coverage below 100% (`GUARD_COVERAGE_MIN`); writes HTML to `<output>/coverage-html/` | No `tests/` directory, or coverage/pytest unavailable |

## Tool bootstrap

Python tools run through `uvx` (`uv`) and markdownlint through `npx`
(`node`). The three Go binaries are downloaded on first use from pinned
GitHub releases into `GUARD_TOOL_CACHE` (default
`~/.cache/guard-my-code/bin`):

| Binary | Default version | Override |
|---|---|---|
| `gitleaks` | `8.30.1` | `GUARD_GITLEAKS_VERSION` |
| `hadolint` | `2.17.0` | `GUARD_HADOLINT_VERSION` |
| `actionlint` | `1.7.12` | `GUARD_ACTIONLINT_VERSION` |

`curl` + `tar` (and `sha256sum`/`shasum`) are used for the download. With
`--offline`, missing binaries cause the corresponding check to skip instead
of downloading.

## Semgrep rules

`semgrep-rules.yml` contains 12 deterministic local rules. The four
`guard.*` rules exercised by fixtures are:

- `guard.sql-injection-fstring` — SQL query built with an f-string/format
  expression instead of bound parameters.
- `guard.command-injection-os-system` — `os.system` called with a dynamic
  command string.
- `guard.weak-hash` — MD5/SHA-1 used for password hashing.
- `guard.insecure-deserialization-pickle` — `pickle.loads` on untrusted data.

Registry rules (`p/python`) are opt-in because they require network and add
~10 seconds per run:

```bash
./guard-my-code.sh target --only sast --semgrep-registry
GUARD_SEMGREP_REGISTRY=1 ./verify-fixtures.sh
```

## Failure findings and summaries

Each failed check is summarized with concrete, actionable finding lines instead
of only its generic description. The scanner extracts the relevant tool lines
(file:line, rule code, package name, advisory, coverage failure, ...) and writes:

- `summary.txt` / console: failed-check findings in full (up to
  `GUARD_MAX_FINDINGS`, default `8`, lines per check; the remaining count and
  log path are appended when truncated),
- `summary.md`: the same table + findings as Markdown for GitHub step summaries,
- `findings.tsv`: one `check<TAB>headline finding` row per failed check for CI
  annotations (e.g. GitHub Actions `::error`).

Examples of extracted findings:

- `deps`: `pyproject.toml: DEP002 'xlrd' defined as a dependency but not used in the codebase`
  (deptry's `DEP001` = missing, `DEP002` = unused, `DEP003` = transitive, etc.)
- `shell`: `./deploy.sh:5: SC2086 (info): Double quote to prevent globbing and word splitting.`
- `cve`: `Found 143 known vulnerabilities...` plus the first blocking advisories
  (package, advisory ID, installed version, fixed version)
- `tests`: `Coverage failure: total of 99 is less than fail-under=100`, low-coverage
  files, or failing `FAILED`/`ERROR` test lines.

Full raw output remains in `logs/<check>.log` and `report.txt`.

## Fast paths

- `--fast` skips `sast` and `tests`.
- `--only format,lint` runs just the named checks; `--skip tests` drops them.
- `pip-audit` runs with `--disable-pip --no-deps` when every requirement is
  a pinned `name==version` entry (from `requirements.txt` or an exported
  `uv.lock`), avoiding pip's resolver and being dramatically faster.
- `PYRIGHT_PYTHON_IGNORE_WARNINGS=1`, `PYTHONDONTWRITEBYTECODE=1`,
  `PIP_DISABLE_PIP_VERSION_CHECK=1`, `SEMGREP_SEND_METRICS=off`, and
  cache/temp dirs inside the output directory avoid network checks and
  target-directory writes.
- `--offline` forbids downloads and network-dependent checks; cached tools
  still run.
