# guard-my-code (local copy)

Local copy of the enhanced deterministic `guard-my-code` scanner used by the
`Guard My Code` GitHub Actions workflow in this repository.

Based on the upstream repo <https://github.com/28d33/guard-my-code>, with the
full fixture proof suite kept there.

## Contents

- `guard-my-code.sh` — read-only, deterministic quality and security scanner.
- `semgrep-rules.yml` — bundled local Semgrep rules loaded by the `sast` check.
- `docs/CHECKS.md` — every check, its tools, skip conditions, and fast paths.
- `docs/OUTPUTS.md` — output directory layout, `report.txt` format, exit codes,
  and read-only guarantees.

## What changed from the original root guard-my-code.sh

- `jscpd` duplicate detection removed.
- Formatting is check-only (`ruff format --check --diff`), never rewrites code.
- Checks run in parallel (`GUARD_JOBS`, default 4) with deterministic report
  order.
- Semgrep runs bundled local rules; `p/python` registry rules are opt-in with
  `--semgrep-registry` (or `GUARD_SEMGREP_REGISTRY=1`).
- Secret scanning works without a `.secrets.baseline` by using a working-tree
  `detect-secrets` scan plus `gitleaks dir` (a baseline is honored when
  present).
- `gitleaks`, `hadolint`, and `actionlint` are downloaded from pinned releases
  into `~/.cache/guard-my-code/bin` on first use.
- Tests run under pytest with branch coverage and require 100% coverage.
- All logs, caches, coverage data, and CVE state stay in the output directory.

## Run locally

The scanner must run against the project code without scanning itself, so
stage the local copy outside the repository first (same as CI does):

```bash
cp -r guard-my-code /tmp/guard-my-code
/tmp/guard-my-code/guard-my-code.sh . -o /tmp/guard-out --no-color
```

Useful options:

```bash
/tmp/guard-my-code/guard-my-code.sh --list
/tmp/guard-my-code/guard-my-code.sh . -o /tmp/guard-out --only sast --no-color
/tmp/guard-my-code/guard-my-code.sh . -o /tmp/guard-out --fast --no-color
/tmp/guard-my-code/guard-my-code.sh . -o /tmp/guard-out --strict --no-color
```

Artifacts are written to the output directory (default
`<target>-guard-output`). The main artifact is `report.txt`, the concatenated
raw output of every selected check. `summary.txt` includes the concrete
findings for every failed check, `summary.md` is its Markdown version for
GitHub step summaries, `findings.tsv` has one headline finding per failed check
for CI annotations, and `results.tsv` / `logs/<check>.log` are also written
there. The target folder is never modified.

Exit codes: `0` all selected checks pass or skip, `1` at least one check
failed, `2` usage error. `--strict` turns skipped checks into failures.

## GitHub Actions

`.github/workflows/guard-my-code.yml` runs on pushes to `main` and
`new_guard_test`, on pull requests, and via manual dispatch:

1. Checks out the repository and sets up Python, `uv`, and Node.js.
2. Runs `uv sync --frozen` and installs `pytest` into the project `.venv`.
3. Moves `guard-my-code/` to `$RUNNER_TEMP/guard-my-code` so the scanner is
   not part of the scanned tree.
4. Runs `guard-my-code.sh` against `$GITHUB_WORKSPACE`, writing outputs to
   `$RUNNER_TEMP/guard-out`.
5. Adds `summary.md` (table plus concrete findings for each failed check) to
   the GitHub step summary, emits a workflow error annotation for each failed
   check from `findings.tsv`, and uploads the full report directory as the
   `guard-my-code-report` artifact even when the scan fails.

The job fails when the scan fails, acting as a quality and security gate.
`~/.cache/guard-my-code` is cached between runs to speed up binary
bootstrapping.

## Requirements

Bash 4.4+, GNU `find`/`xargs`, `curl`, `uv`/`uvx`, and Node.js/`npx` on the
runner or workstation. See `docs/CHECKS.md` for per-check details.
