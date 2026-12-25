# Example 3: Bounded Registry Quota & Owner Lifetime (`BoundedRegistry`)

Demonstrates two common resource/lifecycle bugs in a single minimal model:

1. **Undersized default registry quota**: creating an external context with `NULL` default attributes caps capacity at `DefaultSlots = 2 < |Objects| = 3`, causing the third registration to fail silently while the context remains `"ready"` (`Mutation = "IgnoreCapacityDefault"`).
2. **Deferred cleanup vs owner lifetime**: keeping a raw handle in the cache after an abnormal defer path allows the owner to free the object before cache teardown, triggering a dangling unregister in `CacheDestroy` (`Mutation = "OwnerFreesBeforeUnreg"`).

## Quick Run

```bash
bash scripts/check_tla.sh examples/bounded_registry/BoundedRegistry.tla
```

Expected exit code `0` (`PASS`):
- `NoSilentFullFailure`: caught by `"IgnoreCapacityDefault"` (detects registration overflow in `RegisterObj`; `RunCompose` is scoped solely to `ReachedComposeOk` once all required objects are registered, and `WithinConfiguredCap` is kept `UNWITNESSED` as a constructive helper invariant).
- `NoOpAfterOwnerFree`: caught by `"OwnerFreesBeforeUnreg"`.
- `REACH`: `ReachedComposeOk`, `ReachedDeferredRetain`, `ReachedSafeTeardown` all reachable.
