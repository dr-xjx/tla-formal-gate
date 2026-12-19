# Example 2: Synchronous Offload Executor Shutdown (`ExecutorShutdown`)

This example demonstrates a classic concurrency hang in a single-thread executor that supports synchronous offloading (`RunSync`) and concurrent `Shutdown`:

1. A caller submits a task via `RunSync` and blocks waiting for completion (`waiting = TRUE`, `taskState = "queued"`).
2. Before the worker thread dequeues the task, another thread calls `Shutdown()`.
3. **Two real-world bugs**:
   - **`DropQueuedOnShutdown`**: `Shutdown` clears the queued task and stops the worker without waking the blocked caller. The caller hangs forever (violates safety invariant `NoLostWaiter`).
   - **`ForgetNotifyOnCancel`**: `Shutdown` transitions the task to `"canceling"` and stops the worker, but forgets to notify the condition variable / promise (violates liveness property `CallerAlwaysCompletes`).
4. **Fix (cancel-on-drop)**: While holding the queue mutex, `Shutdown` transitions every queued task to `"canceled"`, clears `waiting`, sets `callerResult = "canceled"`, and notifies the caller before exiting the worker loop.

## Minimal Pseudocode

```cpp
// Buggy: drops queued task without completing the waiter
void Shutdown() {
  std::lock_guard<std::mutex> lk(mu_);
  stopping_ = true;
  queue_.clear();  // Any caller blocked in RunSync hangs forever!
}

// Fixed: cancel-on-drop wakes every waiting caller before clearing
void Shutdown() {
  std::vector<Task> dropped;
  {
    std::lock_guard<std::mutex> lk(mu_);
    stopping_ = true;
    dropped.swap(queue_);
  }
  for (auto& task : dropped) {
    task.CancelAndNotify();  // Sets canceled result and wakes RunSync caller
  }
}
```

## 30-Second Run

From the skill root directory:

```bash
# Formal check (expects PASS, rc=0, witness=2/2 CAUGHT, reach=2/2)
bash scripts/check_tla.sh examples/executor_shutdown/ExecutorShutdown.tla

# Explore mode (expects EXPLORED, rc=4)
bash scripts/check_tla.sh --explore examples/executor_shutdown/ExecutorShutdown.tla
```

See [MAPPING.md](MAPPING.md) for variable mappings, fairness assumptions, regression unit test suggestions, and physical gaps.
