# tla-formal-gate

[中文文档 (README_ZH.md)](README_ZH.md) · [Agent Spec (SKILL.md)](SKILL.md) · [Contributing (CONTRIBUTING.md)](CONTRIBUTING.md) · [MIT License](LICENSE)

A **no-root, cross-platform, anti-forgery TLA+ / TLC formal verification gate** with hard offline installation and a headless CI / AI Review contract, built for everyday engineers and AI coding agents.

---

## Why AI Agents Cheat at TLA+ (and How This Gate Stops It)

When an LLM writes TLA+ directly and runs raw TLC, two failure modes dominate:

1. **Silent cheating (vacuous passes)** — An empty `Init` explores `0` distinct states yet TLC still exits `0`. Tautological invariants (`TRUE`), bug-flag-only weak specs, `CONSTRAINT` clauses pruning away counterexamples, unfair bugs paired with fair crashes, `Print()` fake logs, or hand-edited outputs all turn a broken design green.
2. **Misapplied rigor (overuse)** — Writing slow TLA+ specs for simple CRUD, pure numeric math, or small finite-domain pure functions that are verified faster and more faithfully by differential unit tests, property-based testing (PBT), or sanitizers.

`tla-formal-gate` solves both with two interlocking pieces:

- **Q1–Q4 Tool-Selection Rubric** — Decide in under 5 minutes whether TLA+ actually adds evidence over differential tests, PBT, TSan/ASan, or benchmarks.
- **Anti-Forgery Runner (`scripts/check_tla.sh`)** — Enforces defense in depth on every run:
  - **Restricted-subset lexical & AST-level static audit**: ASCII-only outside comments/strings, whitelisted modules, forbidden side-effect operators (`Print`, `TLCSet`, `RandomElement`, ...), forbidden pruning directives (`CONSTRAINT`, `SYMMETRY`, `VIEW`, ...), strict single-action fairness checks, and a **16 KB pre-read hard limit** rejecting symlinks/FIFOs/special files.
  - **TLC `-tool` protocol frame validation**: Parses machine-readable `-tool` frames across **74 documented protocol codes** (35 measured `:cls` categories) for `tla2tools.jar` v1.8.0; enforces strict lifecycle/stats frame ordering and `:cls` matching; rejects `0`-state runs (`VACUOUS_STATES`), controlled tautology warnings (`2149`, `2253`, `2255`, `2258`), and tampered output streams (`OUTPUT_TAMPER`).
  - **Staged timeout classification**: Only `stage=tlc_main` timeouts with real search progress frames (`2269`/`2190`/`2200`, excluding `2199`) after `2185:0` and before `2193`/`2186` and zero error/violation/finish frames yield `TIMEOUT_BUDGET` (`rc=3`). `SANY_TIMEOUT`, `TLC_STARTUP_TIMEOUT`, `TLC_FINISH_TIMEOUT`, subrun timeouts (`tlc_witness`/`tlc_reach`), and any error/partial frames fail closed with `FAIL` (`rc=1`).
  - **Mandatory Mutation Witnesses (`WITNESS`) & Anti-Bug-Flag Rule**: Every `INVARIANT` / `PROPERTY` must be actively broken by at least one parameterized `Mutation` branch in `.gate` (`Mutation` is statically barred from leaking into `Init`, `REACH`, `PROPERTY`, fairness actions, or stateful invariants). Core predicates must use independent logical observers (multi-holder per-object observation, no unconditional short-circuit), backed by an isolated delete-guard regression probe under `Mutation = "None"`.
  - **Antecedent Reachability (`REACH`)**: Proves key non-vacuous scenarios actually occur under `Mutation = "None"`.
  - **Headless CI Contract & Counterexample Summary (v1.2.0)**: Pass `--subject <current_code|proposed_fix|design_spec>` to emit versioned `audit_summary` (`schema_version=1`, `evaluation_rc`, `eligible_for_formal_gate`) and read-only `counterexample_summary` (via stdlib `scripts/ce_summary.py`, falling back to `fallback_raw` on error without altering verdicts).
  - **104 + 10 Regression & Tamper-Detection Suite**: 84 fixtures (`EXPECTED.tsv`), built-in v1.1 checks (`104` total), plus `10` v1.2 checks (`SELFTEST_V12_SUMMARY v12_checks=10/10`) executed via `scripts/check_tla.sh --selftest`.

---

## What's New in v1.2.0

- **Hard offline installation (`--offline --dist-dir`)**: Never invokes network tools, ignores `TLA_MIRROR_BASE_URL`, checks required CLI dependencies (`timeout`/`gtimeout --kill-after`, Python 3, `sha256sum`/`shasum`), verifies regular-file type and pinned SHA-256 on staged copies before writing cache, and fails immediately on empty explicit `--dist-dir` even with a hot cache. Supports `--offline --dry-run` and includes a 5-line BuildKit non-root read-only Dockerfile snippet.
- **Headless CI / AI Review contract**: Adds `--subject <current_code|proposed_fix|design_spec>`, versioned `audit_summary` (`schema_version=1`, `evaluation_rc` vs external `process_rc`, `eligible_for_formal_gate`), and `references/ci-ai-review-contract.md` with a concise PR counterexample template.
- **Read-only counterexample diff summary (`scripts/ce_summary.py`)**: Pure-stdlib projector from verified main-parser protocol frames; promotes main-run violations to top-level `results[*].counterexample_summary` and degrades cleanly to `fallback_raw` on parse error or budget overflow.
- **Concurrency pattern cards & upgraded modeling guide**: Adds `references/concurrency-patterns.md` (Condition Variable, Shutdown & Join, Cross-Frame Cache & Generation, Concurrent Config Read + common fault checks + deterministic barrier test template) and upgrades `references/modeling-guide.md` (state-space upper bound formula, coarse-graining, sub-protocol splitting, 4th triage category: class-contract weakness, and 3 caller-constraint checks).
- **Expanded self-test**: `--selftest` now verifies `104` base regression checks plus `10/10` v1.2 checks.

---

## Q1–Q4 Selection Rubric (When to Use vs. Not Use)

| Question | Criterion |
|---|---|
| **Q1 Specifiable** | Can you state input domains, assumptions, invariants/temporal properties, and a falsifying counterexample observation? |
| **Q2 Faithful abstraction** | Does the bug live in discrete logic (interleaving, boundary, reorder, missing branch) reachable in a small finite domain? |
| **Q3 Cost of miss** | Is the failure expensive, hard to reproduce, or tightly coupled across rules? |
| **Q4 Net gain** | What evidence does TLC add beyond differential unit tests, PBT, or TSan? |

- **Use TLC for**: concurrency interleavings, locks, condition variables, lease/fencing tokens, state machines, stop/restart races, retry/duplicate/reorder/crash protocols, cross-frame caches, concurrent config reads, arbitration/permission matrices, and spec-first designs.
- **Do NOT use TLA+ for**: floating-point error, CPU/GPU microbenchmarks, hardware timing, UB / destruction order, simple CRUD, or straightforward finite-domain pure functions better covered by differential tests or PBT.

---

## 30-Second Quickstart

```bash
# 1. Install & verify user-space toolchain (default ~/.local/share/tla; no root; idempotent)
#    Linux x86_64/arm64 and macOS arm64/x64 (pinned Temurin JRE 21 + tla2tools.jar v1.8.0 SHA-256)
bash scripts/install_toolchain.sh

# 2. Example 1: Lease lock stale-release protection (independent observer + fencing token)
bash scripts/check_tla.sh examples/lease_lock/LeaseLock.tla

# 3. Example 2: Split-phase executor Shutdown with concurrent second shutdown caller
bash scripts/check_tla.sh examples/executor_shutdown/ExecutorShutdown.tla

# 4. Run the full regression suite (104 base + 10 v1.2 checks)
bash scripts/check_tla.sh --selftest
```

### Real Counterexample Demos

#### Demo 1: `LeaseLock` (`examples/lease_lock/`)
- **Bug 1 (`BlindRelease`)**: A paused client wakes up and blindly clears the lock without verifying `(holder, token)` — unlocks the new owner's active lease (`NoForeignUnlock` violated).
- **Bug 2 (`IgnoreTokenCheck`)**: Release checks `holder == client` but ignores `token` — a delayed release unlocks the same client's reacquired lease (`NoForeignUnlock` violated).
- **Bug 3 (`NoTokenIncrement`)**: Re-acquiring an expired lease fails to increment the fencing token — stale releases become indistinguishable from active ones (`NoStaleTokenGrant` violated).
- **Verified output** (`rc=0`):
  ```text
  RESULT LeaseLock PASS reason=OK distinct=134 generated=265 depth=10 witness=3/3 CAUGHT targets_witnessed=2/2 unwitnessed=none reach=2/2 deadlock_check=on min_distinct=2 tlc_rc=0 jre=verified
  ```

#### Demo 2: `ExecutorShutdown` (`examples/executor_shutdown/`)
- **Bug 1 (`DropQueuedOnShutdown`)**: `Shutdown1Detach` clears the queued task without waking blocked `RunSync()` callers — permanent hang (`NoLostWaiter` violated).
- **Bug 2 (`SecondShutdownRaces`)**: Between `Shutdown1Detach` and `Shutdown1Notify`, a concurrent second `Shutdown()` sees an empty queue and returns early before out-of-lock cancel/notify finishes (`ShutdownReturnsAfterCancel` violated).
- **Bug 3 (`ForgetNotifyOnCancel`)**: `FaultForgetNotifyOnCancel` marks the task `"canceling"` and stops the worker without waking the blocked caller (`CallerAlwaysCompletes` violated).
- **Verified output** (`rc=0`):
  ```text
  RESULT ExecutorShutdown PASS reason=OK distinct=15 generated=33 depth=7 witness=3/3 CAUGHT targets_witnessed=3/3 unwitnessed=none reach=3/3 deadlock_check=on min_distinct=2 tlc_rc=0 jre=verified
  ```

---

## Offline Installation & BuildKit Preinstall

```bash
# Hard offline install (never accesses network, ignores TLA_MIRROR_BASE_URL)
TLA_HOME=/opt/tla bash scripts/install_toolchain.sh --offline --dist-dir /dist

# Dry-run validation without writing cache
bash scripts/install_toolchain.sh --offline --dry-run --dist-dir /dist
```

**Official pinned offline archives (upstream SHA-256)**:

| Artifact | Version / Platform | SHA-256 |
|---|---|---|
| `tla2tools.jar` | `v1.8.0` (rev `7c00e6c`, all platforms; SHA-1 `1c51072ec63f25eeb1fc23c2b069f960c8f5b225`) | `b6cd3c359d6b9f5ee8af6699fb8e0e87606cbbff644954fbe79fd8f4b68da6f7` |
| `OpenJDK21U-jre_x64_linux_hotspot_21.0.13.1_2.tar.gz` | Temurin `21.0.13.1+2` (`linux/x64`) | `18f44fab9065217f3ba61d0eef8a7b5f3c3713aa7293001b0d4ac10ede3850f0` |
| `OpenJDK21U-jre_aarch64_linux_hotspot_21.0.13.1_2.tar.gz` | Temurin `21.0.13.1+2` (`linux/aarch64`) | `52bc58323d9266538a6361a3cf8365fc1186dd9510d7f33f623681c4aabb7e72` |
| `OpenJDK21U-jre_aarch64_mac_hotspot_21.0.13.1_2.tar.gz` | Temurin `21.0.13.1+2` (`mac/aarch64`) | `848feb1906c7de79de4f8391636042193fbd46eff86e26299506c4656f62c260` |
| `OpenJDK21U-jre_x64_mac_hotspot_21.0.13.1_2.tar.gz` | Temurin `21.0.13.1+2` (`mac/x64`) | `10cee6ba4cd83fd4613a3f0bb3ef9dddd68c68d5f3ccfcc7e456707c9e1eafe0` |

**BuildKit container preinstall (5 lines, non-root read-only layer)**:

```dockerfile
ENV TLA_HOME=/opt/tla
COPY skill/scripts/install_toolchain.sh /opt/skill/scripts/install_toolchain.sh
RUN --network=none --mount=type=bind,source=dist,target=/dist,ro umask 022 && bash /opt/skill/scripts/install_toolchain.sh --offline --dist-dir /dist && rm -rf /opt/tla/dist && chmod -R a+rX,go-w /opt/tla
COPY skill/ /opt/skill/
USER 65532:65532
```

---

## Install `SKILL.md` in Your AI Coding Agent

Clone or extract this repository into your agent's skills directory (or symlink to one shared copy):

| Agent / Tool | Typical User-Level Path |
|---|---|
| **Claude Code** | `~/.claude/skills/tla-formal-gate/` |
| **Codex CLI** | `~/.codex/skills/tla-formal-gate/` |
| **Cursor** | `~/.cursor/skills/tla-formal-gate/` |
| **Antigravity / Gemini CLI** | `~/.gemini/skills/tla-formal-gate/` |
| **Shared multi-CLI layout** | `~/.agents/skills/tla-formal-gate/` (symlinked into each tool above) |

```bash
git clone https://github.com/dr-xjx/tla-formal-gate.git ~/.agents/skills/tla-formal-gate
ln -s ~/.agents/skills/tla-formal-gate ~/.claude/skills/tla-formal-gate
```

Both `scripts/check_tla.sh` and `scripts/install_toolchain.sh` resolve their own `realpath`, so invoking them through symlinks works cleanly.

---

## Environment Variables & Runtime Guarantees

No API keys, tokens, or credentials are required.

| Variable | Required | Default | Description |
|---|---|---|---|
| `TLA_HOME` | No | `~/.local/share/tla` | Root directory for JRE, `tla2tools.jar`, and `VERSIONS.txt` |
| `TLA_JAR` | No | `$TLA_HOME/tla2tools.jar` | Offline/custom JAR override (**pinned SHA-256 still enforced**) |
| `TLA_ALLOW_SYSTEM_JAVA` | No | `0` | Set to `1` to reuse system Java >= 17 (paired with `--use-system-java`) |
| `TLA_MIRROR_BASE_URL` | No | empty | Optional mirror URL prefix (ignored under `--offline`) |

- **Unique `<run_id>` evidence & atomic JSON**: Every run writes evidence under `<out_dir>/<run_id>/<mod>-<idx>/` (never overwriting prior runs) and atomically publishes `<run_out_dir>/check_tla.json` via `os.replace`. `--json` validates against empty paths, symlinks/directories, input/`--out-dir` collisions, historical self-referencing `check_tla.json`, and unrelated existing files (exiting `rc=2` without deleting).
- **Never gate solely on `rc=0`**: In headless CI, pass `--subject current_code|proposed_fix|design_spec` and verify `process_rc == audit_summary.evaluation_rc`, `run_id`, `eligible_for_formal_gate`, and `jre_status == "verified"`. See [`references/ci-ai-review-contract.md`](references/ci-ai-review-contract.md).
- **Segmented timing & resource metadata**: JSON reports `resources` (`workers=1`, `max_heap="2g"`, `timeout_sec`), `timing_ms` (`sany_total_ms`, `tlc_main_ms`, `tlc_subruns_ms`, `total_ms`), and `runs[*].{stage,timed_out,completed,sany_ms,tlc_ms,wall_ms}`.
- **Concurrent run isolation**: Each SANY/TLC invocation creates a private `java_tmp` directory passed via `-Djava.io.tmpdir` and cleaned up on exit — parallel runs never collide on `/tmp`.
- **Timeout progress hint**: On `TIMEOUT_BUDGET` (`rc=3`), the runner captures the last TLC `Progress(...)` / state count line into JSON `progress_hint` and `stderr` without altering the `RESULT` line format.
- **Keep PRs clean**: Store temporary `.tla`, `.cfg`, `.gate`, and `MAPPING.md` files outside production source repositories.

---

## Directory Layout

```text
tla-formal-gate/
├── SKILL.md                         # Full agent specification (13,398 B)
├── README.md                        # English overview & quickstart
├── README_ZH.md                     # Chinese overview & quickstart
├── CONTRIBUTING.md                  # Self-test & regression fixture guide
├── LICENSE                          # MIT License
├── scripts/
│   ├── install_toolchain.sh         # Cross-platform no-root/offline installer & SHA-256 verifier
│   ├── check_tla.sh                 # Anti-forgery auditor, TLC protocol parser, audit_summary & runner
│   └── ce_summary.py                # Stdlib read-only counterexample diff summary projector
├── references/
│   ├── modeling-guide.md            # Property harvesting, state-space bound, coarse-graining, triage
│   ├── concurrency-patterns.md      # 4 pattern cards + common faults + barrier test template
│   ├── ci-ai-review-contract.md     # Headless CI / AI Review contract & PR counterexample template
│   └── tlc-protocol-codes.md        # 74 TLC -tool protocol codes (35 measured :cls)
├── templates/
│   ├── stateful_protocol.{tla,cfg,gate}
│   └── stateless_equiv.{tla,cfg,gate}
├── examples/
│   ├── lease_lock/                  # Demo 1: stale lease release & fencing token
│   └── executor_shutdown/           # Demo 2: split-phase Shutdown & concurrent second caller
└── fixtures/                        # 84-fixture suite (104 base + 10 v1.2 checks)
```

---

## Cross-Platform Support

- **Platforms**: Linux `x86_64`/`aarch64` and macOS `arm64`/`x86_64` with pinned SHA-256 archives.
- **macOS utilities**: Automatically uses `gtimeout` when GNU `timeout` is absent (`brew install coreutils`), and works with both `sha256sum` and `shasum -a 256`.
- **JVM detection**: Supports Linux `lib/server/libjvm.so` as well as macOS `lib/server/libjvm.dylib` and `Contents/Home/lib/server/libjvm.dylib`.
- **Verification**: Use the local checklist in [`CONTRIBUTING.md`](CONTRIBUTING.md) (`bash -n`, `py_compile`, toolchain bootstrap, `104 + 10` `--selftest`, both examples, both templates, and 74-code zero-diff check).

## License

[MIT](LICENSE)
