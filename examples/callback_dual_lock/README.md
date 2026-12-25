# Example 4: Cross-Class Callback Dual-Lock ABBA (`CallbackDualLock`)

Demonstrates a classic cross-class lock inversion deadlock that single-class modeling misses:

- **Thread 1 (registration)**: acquires `modLock`, then calls into the aggregator and acquires `aggLock`.
- **Thread 2 (event callback)**: acquires `aggLock`, then invokes the module callback which acquires `modLock`.
- **Bug (`Mutation = "HoldLockAcrossCallback"`)**: holding `aggLock` across the callback creates an ABBA deadlock cycle.
- **Fix (`Mutation = "None"`)**: releasing `aggLock` (after updating/snapshotting state) before invoking the callback breaks the cycle.

## Quick Run

```bash
bash scripts/check_tla.sh examples/callback_dual_lock/CallbackDualLock.tla
```

Expected exit code `0` (`PASS`):
- **Wait-cycle invariant witness (`tlc_rc=12`)**: with `NoLockInversion` declared in `.cfg` (and `CHECK_DEADLOCK TRUE` enabled), `WITNESS "HoldLockAcrossCallback" INVARIANT:NoLockInversion` catches the opposite-order wait cycle one step before deadlock.
- **Raw `DEADLOCK` witness (`tlc_rc=11`)**: because `scripts/check_tla.sh` keeps main `.cfg` invariants during witness runs and TLC checks invariants before deadlock, a single `.gate` file cannot report both `INVARIANT:NoLockInversion` (`tlc_rc=12`) and raw `DEADLOCK` (`tlc_rc=11`) for the same mutation. To capture raw `DEADLOCK` (`tlc_rc=11`), run a separate model/config with `NoLockInversion` omitted and `CHECK_DEADLOCK TRUE`.
- **Reachability**: `ReachedBothDone` and `ReachedCallbackRan` are both reachable.
