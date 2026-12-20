# Output layout and exit codes

Running:

```bash
./guard-my-code.sh /path/to/project -o /tmp/scan-out
```

writes everything under `/tmp/scan-out`:

```
/tmp/scan-out/
├── report.txt        # concatenated raw output of every selected check (main artifact)
├── summary.txt       # plain-text summary table + findings for failed checks
├── summary.md        # Markdown summary for GitHub Actions step summaries
├── findings.tsv      # check<TAB>headline finding for every failed check
├── results.tsv       # status, check, exit code, duration_s, description
├── logs/
│   ├── <check>.log   # raw output of one check (tool version printed at top)
│   ├── <check>.rc    # exit code
│   └── <check>.dur   # duration in seconds
├── coverage-html/    # generated when the tests check runs
├── cve-state.json    # CVE tracker memory (only created/updated by cve)
├── cve-waivers.json  # waiver template when advisories need accepting
├── cve-report.md     # CVE report when advisories are found
└── work/             # scratch data (temp files, coverage data, detect-secrets JSON)
```

`report.txt` starts with a header identifying the target, output directory,
UTC timestamp, and selected checks. Each check then appears as:

```
==================== [pass|fail|skip] <check> ====================
# check: <check>
# description: <description>
# exit_code: <0|1|200>
# duration_s: <seconds>
---- output ----
<raw tool output>
```

A summary table is appended at the end, followed by a `failed check findings`
block with the concrete finding lines for every failed check. `summary.md`
contains the same information as a Markdown table plus fenced findings sections
(ready for `$GITHUB_STEP_SUMMARY`), and `findings.tsv` has one tab-separated
headline finding per failed check for CI annotations. When a check has more
than `GUARD_MAX_FINDINGS` (default 8) finding lines only the first lines are
shown, followed by the remaining count and the log path.

## Exit codes

| Code | Meaning |
|---|---|
| `0` | All selected checks passed or skipped (skips count as failures with `--strict`) |
| `1` | At least one selected check failed |
| `2` | Usage error (missing/invalid target, bad option) |

`results.tsv` uses the same exit codes per row and a `status` of
`pass`, `fail`, or `skip`.

## CVE tracking and waivers

The `cve` check keeps state between runs so it can highlight **new**,
**reopened**, **open**, and **resolved** advisories. By default state lives
in `<output>/cve-state.json` so the target is never written to.

To accept a risk, add an entry to a waivers file (default
`<target>/.guard/cve-waivers.json` if present, otherwise
`<output>/cve-waivers.json`):

```json
[
  {"id": "CVE-2024-12345", "package": "example", "reason": "not reachable", "expires": "2027-01-01"}
]
```

Override locations with `GUARD_CVE_STATE` and `GUARD_CVE_WAIVERS`.

## Read-only guarantees

`guard-my-code.sh` never writes to the target folder:

- Ruff formatting runs with `--check --diff --no-cache`.
- `PYTHONDONTWRITEBYTECODE=1` prevents `__pycache__`.
- pytest runs with `-p no:cacheprovider`.
- Coverage data, HTML reports, caches, temp files, logs, and CVE state all
  go to the output directory (or system temp removed after each run).
- `RUFF_CACHE_DIR` and semgrep/tool caches are directed outside the target.
