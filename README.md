# tla-formal-gate

[中文文档 (README_ZH.md)](README_ZH.md) · [Agent Spec (SKILL.md)](SKILL.md) · [Contributing (CONTRIBUTING.md)](CONTRIBUTING.md) · [MIT License](LICENSE)

A **no-root, cross-platform, anti-forgery TLA+ / TLC formal verification gate** built for everyday engineers and AI coding agents.

---

## Why AI Agents Cheat at TLA+ (and How This Gate Stops It)

When an LLM writes TLA+ directly and runs raw TLC, two failure modes dominate:

1. **Silent cheating (vacuous passes)** — An empty `Init` explores `0` distinct states yet TLC still exits `0`. Tautological invariants (`TRUE`), `CONSTRAINT` clauses pruning away counterexamples, unfair bugs paired with fair crashes, `Print()` fake logs, or hand-edited outputs all turn a broken design green.
2. **Misapplied rigor (overuse)** — Writing slow TLA+ specs for simple CRUD, pure numeric math, or small finite-domain pure functions that are verified faster and more faithfully by differential unit tests, property-based testing (PBT), or sanitizers.

`tla-formal-gate` solves both with two interlocking pieces:

- **Q1–Q4 Tool-Selection Rubric** — Decide in under 5 minutes whether TLA+ actually adds evidence over differential tests, PBT, TSan/ASan, or benchmarks.
- **Anti-Forgery Runner (`scripts/check_tla.sh`)** — Enforces defense in depth on every run:
  - **Restricted-subset lexical & AST-level static audit**: ASCII-only outside comments/strings, whitelisted modules, forbidden side-effect operators (`Print`, `TLCSet`, `RandomElement`, ...), forbidden pruning directives (`CONSTRAINT`, `SYMMETRY`, `VIEW`, ...), and strict single-action fairness checks.
  - **TLC `-tool` protocol frame validation**: Parses machine-readable `-tool` frames across **74 documented protocol codes** (35 measured `:cls` categories) for `tla2tools.jar` v1.8.0; rejects `0`-state runs (`VACUOUS_STATES`), controlled tautology warnings (`2149`, `2253`, `2255`, `2258`), and tampered output streams (`OUTPUT_TAMPER`).
  - **Mandatory Mutation Witnesses (`WITNESS`)**: Every `INVARIANT` / `PROPERTY` must be actively broken by at least one parameterized `Mutation` branch in `.gate` (`Mutation` is statically barred from leaking into `Init`, `REACH`, `PROPERTY`, fairness actions, or stateful invariants).
  - **Antecedent Reachability (`REACH`)**: Proves key non-vacuous scenarios actually occur under `Mutation = "None"`.
  - **73-Case Regression & Tamper-Detection Suite**: Every rule and parser edge case is continuously tested via `scripts/check_tla.sh --selftest`.

---

## Q1–Q4 Selection Rubric (When to Use vs. Not Use)

| Question | Criterion |
|---|---|
| **Q1 Specifiable** | Can you state input domains, assumptions, invariants/temporal properties, and a falsifying counterexample observation? |
| **Q2 Faithful abstraction** | Does the bug live in discrete logic (interleaving, boundary, reorder, missing branch) reachable in a small finite domain? |
| **Q3 Cost of miss** | Is the failure expensive, hard to reproduce, or tightly coupled across rules? |
| **Q4 Net gain** | What evidence does TLC add beyond differential unit tests, PBT, or TSan? |

- **Use TLC for**: concurrency interleavings, locks, condition variables, lease/fencing tokens, state machines, stop/restart races, retry/duplicate/reorder/crash protocols, cross-frame caches, arbitration/permission matrices, and spec-first designs.
- **Do NOT use TLA+ for**: floating-point error, CPU/GPU microbenchmarks, hardware timing, UB / destruction order, simple CRUD, or straightforward finite-domain pure functions better covered by differential tests or PBT.

---

## 30-Second Quickstart

```bash
# 1. Install & verify user-space toolchain (default ~/.local/share/tla; no root; idempotent)
#    Linux x86_64/arm64 and macOS arm64/x64 (pinned Temurin JRE 21 + tla2tools.jar v1.8.0 SHA-256)
bash scripts/install_toolchain.sh

# 2. Example 1: Lease lock stale-release protection (fencing token)
bash scripts/check_tla.sh examples/lease_lock/LeaseLock.tla

# 3. Example 2: Synchronous executor Shutdown hang vs. cancel-on-drop fix
bash scripts/check_tla.sh examples/executor_shutdown/ExecutorShutdown.tla

# 4. Run the full 73-fixture anti-forgery regression suite
bash scripts/check_tla.sh --selftest
```

### Real Counterexample Demos

#### Demo 1: `LeaseLock` (`examples/lease_lock/`)
- **Bug 1 (`BlindRelease`)**: A paused client wakes up and blindly clears the lock without verifying `(holder, token)` — unlocks the new owner's active lease (`NoForeignUnlock` violated).
- **Bug 2 (`NoTokenIncrement`)**: Re-acquiring an expired lease fails to increment the fencing token — stale releases become indistinguishable from active ones (`NoStaleTokenGrant` violated).
- **Verified output** (`rc=0`):
  ```text
  RESULT LeaseLock PASS reason=OK distinct=134 generated=265 depth=10 witness=2/2 CAUGHT targets_witnessed=2/2 unwitnessed=none reach=2/2 deadlock_check=on min_distinct=2 tlc_rc=0 jre=verified
  ```

#### Demo 2: `ExecutorShutdown` (`examples/executor_shutdown/`)
- **Bug 1 (`DropQueuedOnShutdown`)**: `Shutdown()` clears queued tasks without waking blocked `RunSync()` callers — permanent hang (`NoLostWaiter` violated).
- **Bug 2 (`ForgetNotifyOnCancel`)**: `Shutdown()` marks tasks `"canceling"` but forgets to notify the condition variable/promise — caller never completes (`CallerAlwaysCompletes` violated).
- **Verified output** (`rc=0`):
  ```text
  RESULT ExecutorShutdown PASS reason=OK distinct=9 generated=18 depth=6 witness=2/2 CAUGHT targets_witnessed=2/2 unwitnessed=none reach=2/2 deadlock_check=on min_distinct=2 tlc_rc=0 jre=verified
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
| `TLA_MIRROR_BASE_URL` | No | empty | Optional mirror URL prefix (falls back to official GitHub releases) |

- **Concurrent run isolation**: Each SANY/TLC invocation creates a private `java_tmp` directory passed via `-Djava.io.tmpdir` and cleaned up on exit — parallel runs never collide on `/tmp`.
- **Timeout progress hint**: On `TIMEOUT_BUDGET` (`rc=3`), the runner captures the last TLC `Progress(...)` / state count line into JSON `progress_hint` and `stderr` without altering the `RESULT` line format.
- **Keep PRs clean**: Store temporary `.tla`, `.cfg`, `.gate`, and `MAPPING.md` files outside production source repositories.

---

## Directory Layout

```text
tla-formal-gate/
├── SKILL.md                         # Compact agent specification
├── README.md                        # English overview & quickstart
├── README_ZH.md                     # Chinese overview & quickstart
├── CONTRIBUTING.md                  # Self-test & regression fixture guide
├── LICENSE                          # MIT License
├── scripts/
│   ├── install_toolchain.sh         # Cross-platform no-root installer & SHA-256 verifier
│   └── check_tla.sh                 # Anti-forgery auditor, TLC protocol parser & runner
├── references/
│   ├── modeling-guide.md            # Property harvesting, state reduction & triage
│   └── tlc-protocol-codes.md        # 74 TLC -tool protocol codes (35 measured :cls)
├── templates/
│   ├── stateful_protocol.{tla,cfg,gate}
│   └── stateless_equiv.{tla,cfg,gate}
├── examples/
│   ├── lease_lock/                  # Demo 1: stale lease release & fencing token
│   └── executor_shutdown/           # Demo 2: RunSync vs. Shutdown hang & cancel-on-drop
└── fixtures/                        # 73-case regression & tamper-detection suite (EXPECTED.tsv)
```

---

## Cross-Platform Support

- **Platforms**: Linux `x86_64`/`aarch64` and macOS `arm64`/`x86_64` with pinned SHA-256 archives.
- **macOS utilities**: Automatically uses `gtimeout` when GNU `timeout` is absent (`brew install coreutils`), and works with both `sha256sum` and `shasum -a 256`.
- **JVM detection**: Supports Linux `lib/server/libjvm.so` as well as macOS `lib/server/libjvm.dylib` and `Contents/Home/lib/server/libjvm.dylib`.
- **Verification**: Use the local checklist in [`CONTRIBUTING.md`](CONTRIBUTING.md) (`bash -n`, toolchain bootstrap, 73/73 `--selftest`, both examples, both templates, and 74-code zero-diff check).

## License

[MIT](LICENSE)
