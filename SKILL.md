---
name: tla-formal-gate
description: "Use when designing, debugging, or verifying high-risk concurrent/distributed logic, locks, condition variables, fencing tokens, state machines, protocols, retries/reordering/duplicates, cross-frame caches, arbitration/permission matrices, or lifecycle stop/restart races using TLA+/TLC with anti-forgery auditing (scripts/check_tla.sh). Do NOT use for pure floating-point math, CPU/GPU microbenchmarks, hardware timing, simple CRUD, or straightforward finite-domain pure functions better covered by differential/property-based tests."
---

# TLA+ / TLC Formal Verification Gate (`tla-formal-gate`)

A **no-root, cross-platform, anti-forgery TLA+/TLC verification gate** for engineers and AI coding agents. It addresses two failure modes:
1. **Overuse**: Use the Q1–Q4 rubric before building a model so TLA+ is applied only where it beats unit tests, PBT, or sanitizers.
2. **Silent cheating**: Run `scripts/check_tla.sh` to enforce restricted-subset static auditing, `.cfg`/`.gate` rules, parameterized mutation witnesses (`WITNESS`), antecedent reachability (`REACH`), and TLC `-tool` protocol frame validation.

## 1. Q1–Q4 Tool Selection Rubric

- **Q1 Specifiable**: Can you write input domain, assumptions, invariants/temporal properties, and a falsifying counterexample observation?
- **Q2 Faithful abstraction**: Does the risk live in discrete logic (interleaving, boundaries, reorder, missing branch) reachable in a small finite domain?
- **Q3 Cost of miss**: Is the bug high-impact, hard to reproduce, or tightly coupled across rules?
- **Q4 Net gain**: What evidence does TLC add beyond differential unit tests, property-based tests (PBT), or TSan?

| Use TLC | Do NOT use TLA+ |
|---|---|
| New protocols, leases/locks/fencing tokens, condvars, stop/restart races | Small finite-domain pure functions (use differential tests) |
| Retries/drops/reorders/crashes, liveness fairness (`<>`, `~>`) | Large-domain pure functions (use PBT + shrinking) |
| Cross-frame caches, arbitration/permission matrices, high-risk regressions | Floating-point error, microbenchmarks, hardware timing, UB/dtor order, simple CRUD |

## 2. Budgets & Circuit Breakers

- Assessment `<= 5 min`; first model `<= 10 min`; total per task `<= 45 min`; `<= 2` models.
- Per model: `.tla <= 250 lines / 16384 B / 300 B per line`; `.cfg <= 60 lines`; `.gate <= 40 lines`.
- Timeouts: SANY `60 s`; TLC default `--timeout 120` (max `600 s`).
- **Breaker 1 (Real counterexample)**: Keep the trace and fix or report it. Never downgrade to hide a counterexample.
- **Breaker 2 (State explosion)**: Shrink constants and inspect JSON `progress_hint`. If still timing out (`rc=3`), record gaps and substitute verification.

## 3. Closed-Loop Workflow (Two Modes)

> **Isolation rule**: Keep temporary `.tla` / `.cfg` / `.gate` / `MAPPING.md` files outside production PRs.

**3-step modeling checklist** (`references/modeling-guide.md`):
1. Harvest properties (`INVARIANT` for bad states, `PROPERTY` for eventual progress, `WF_`/`SF_` only on normal progress).
2. Compress state (2 actors / 2 slots / 2 rounds, strip payloads, finite bounds).
3. Triage counterexamples (real bug / missing code guard / overly strong property — never drop real interleavings just to turn green).

Steps:
1. **Toolchain**: Run `bash scripts/install_toolchain.sh` if missing (no root; Linux/macOS x86_64/arm64).
2. **Explore first**: Model current behavior faithfully and run `bash scripts/check_tla.sh --explore <Model>.tla` (expects `EXPLORED`/`rc=4`, or catches `VIOLATION_*`/`DEADLOCK`).
3. **When a real bug is found**:
   - **Read-only audit mode**: Do not edit source code; deliver the minimal counterexample trace, `file:line` mapping, and minimal fix recommendation.
   - **Dev / fix mode**: Write a minimal failing regression test reproducing the interleaving -> fix the code (green) -> keep `Mutation = "CurrentCodeBug"` vs `"None"` and re-run `check_tla.sh` to `PASS` (`rc=0`).
4. **When no bug is found**: Construct a `Mutation` for each defect hypothesis, add `WITNESS` for every target (or rare `UNWITNESSED`) and `>= 1` `REACH` in `.gate`, then run to `PASS` (`rc=0`).
5. **Write 4-section `MAPPING.md`**: (1) variables/actions <-> `file:line` & atomicity assumptions; (2) fairness progressors (never faults); (3) constants/faults <-> regression tests; (4) physical gaps (wall clock, memory order, ABI, TOCTOU).
6. **Standard result wording**:
   > "Under constants `<values>`, assumptions `<list>`, and targets `<names>`, exploring `<D>` distinct states found no counterexample" (plus fairness list for temporal properties).
   > `check_tla.sh` `PASS` (`rc=0`) is a **necessary** gate, not a full proof; review `MAPPING.md` and fault-injection tests.

## 4. Common Commands (Relative to Skill Root)

```bash
bash scripts/install_toolchain.sh                               # No-root install & SHA-256 check
bash scripts/check_tla.sh --version                             # Version & pinned checksum
bash scripts/check_tla.sh --explore <Model>.tla                 # Pre-check without .gate (rc=4)
bash scripts/check_tla.sh --json out.json --out-dir ./ev <Model>.tla
bash scripts/check_tla.sh --selftest                            # 73-case regression suite
```

## 5. Environment Variables

No API tokens, passwords, or credentials are required. Optional environment variables:

| Variable | Required | Default | Purpose |
|---|---|---|---|
| `TLA_HOME` | No | `~/.local/share/tla` | User-space toolchain directory |
| `TLA_JAR` | No | `$TLA_HOME/tla2tools.jar` | Offline/custom JAR path (pinned SHA-256 still enforced) |
| `TLA_ALLOW_SYSTEM_JAVA` | No | `0` | Set to `1` to reuse system Java >= 17 (with `--use-system-java`) |
| `TLA_MIRROR_BASE_URL` | No | empty | Optional download mirror prefix with official fallback |

## 6. Anti-Forgery Rules & Exit Codes

- Co-located triplet: `<Model>.tla`, `.cfg`, `.gate` (module name matches filename).
- Restricted audit: ASCII-only outside comments/strings; no `Print`/`TLCSet`/`RandomElement`; forbidden `CONSTRAINT`/`SYMMETRY`/`VIEW`/`ACTION_CONSTRAINT`/`ALIAS`/`POSTCONDITION`; main `.cfg` sets `Mutation = "None"`; single-action `WF_`/`SF_` only; `Mutation` barred from `Init`/`REACH`/`PROPERTY`/fairness/stateful invariants; isolated `env -i` + private `-Djava.io.tmpdir` execution; `CHECK_DEADLOCK FALSE` requires a witnessed `PROPERTY`.
- **Exit codes**: `0` `PASS`/selftest ok; `1` `FAIL`; `2` usage/missing toolchain/SHA-256 mismatch; `3` `TIMEOUT_BUDGET` (with JSON `progress_hint`); `4` `--explore` `EXPLORED`.
- See `references/tlc-protocol-codes.md` for all 74 TLC `-tool` protocol codes (35 measured `:cls`).

## 7. References, Templates & Examples

- Modeling guide: `references/modeling-guide.md`
- 74 TLC protocol codes: `references/tlc-protocol-codes.md`
- Templates: `templates/stateful_protocol.{tla,cfg,gate}`, `templates/stateless_equiv.{tla,cfg,gate}`
- Examples: `examples/lease_lock/`, `examples/executor_shutdown/`
