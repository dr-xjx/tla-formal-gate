# Contributing to `tla-formal-gate`

Thank you for helping improve `tla-formal-gate`! All contributions are licensed under the [MIT License](LICENSE).

## Prerequisites

- Bash 4+ (or macOS system Bash 3.2+; `scripts/` avoids Bash-4-only syntax)
- Python 3
- `curl` or `wget`, `tar`
- Optional on macOS: `brew install coreutils` (provides `gtimeout`)

Bootstrap the pinned user-space TLA+ toolchain:

```bash
bash scripts/install_toolchain.sh
```

## Local Verification Checklist

Before opening a pull request, run all checks below:

```bash
# 1. Shell & Python syntax check (avoid leaving __pycache__)
bash -n scripts/check_tla.sh scripts/install_toolchain.sh
PYTHONDONTWRITEBYTECODE=1 python3 -m py_compile scripts/ce_summary.py

# 2. Full regression & tamper-detection suite (104 base + 10 v1.2 checks)
PYTHONDONTWRITEBYTECODE=1 bash scripts/check_tla.sh --selftest

# 3. Built-in examples
PYTHONDONTWRITEBYTECODE=1 bash scripts/check_tla.sh examples/lease_lock/LeaseLock.tla
PYTHONDONTWRITEBYTECODE=1 bash scripts/check_tla.sh examples/executor_shutdown/ExecutorShutdown.tla

# 4. Built-in templates
PYTHONDONTWRITEBYTECODE=1 bash scripts/check_tla.sh templates/stateful_protocol.tla
PYTHONDONTWRITEBYTECODE=1 bash scripts/check_tla.sh templates/stateless_equiv.tla
```

## Adding a Regression Fixture

1. Create a new directory under `fixtures/<fixture_name>/` matching the rule or parser edge case you want to protect (e.g., `fail_*`, `pass_*`, `explore_*`, `parser_*`, or `timeout_*`).
   - Model fixtures contain `<fixture_name>.tla`, `<fixture_name>.cfg`, and (unless testing `--explore`) `<fixture_name>.gate`.
   - Parser/timeout fixtures contain raw `-tool` output and expected exit code files following existing `fixtures/parser_*/` and `fixtures/timeout_*/` directories.
2. Add the expected row to `fixtures/EXPECTED.tsv` (tab-separated columns matching existing rows).
3. Run `bash scripts/check_tla.sh --selftest` and confirm the updated total passes cleanly.
4. Keep each fixture minimal and focused on a single invariant, audit rule, or protocol edge case.

## Updating `tla2tools.jar` or Protocol Codes

`scripts/check_tla.sh` and `references/tlc-protocol-codes.md` must stay in exact 1-to-1 sync:

- Update the pinned SHA-1/SHA-256 constants in both `scripts/install_toolchain.sh` and `scripts/check_tla.sh`.
- Update the 4 code sets (`REJECTED_WARNINGS`, `CFG_ERROR_CODES`, `KNOWN_DECISIVE_ERRORS`, `KNOWN_INFO_OR_TRACE`) in `scripts/check_tla.sh` and the corresponding tables in `references/tlc-protocol-codes.md`.
- Ensure zero symmetric difference between the script sets and the reference document before submitting changes.
