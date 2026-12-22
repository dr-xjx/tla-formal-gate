# Example 2: Synchronous Offload Executor Shutdown (`ExecutorShutdown`)

This example demonstrates three classic concurrency bugs in a single-thread executor supporting synchronous offloading (`RunSync`) and concurrent `Shutdown`:

1. A caller submits a task via `RunSync` and blocks waiting for completion (`waiting = TRUE`, `taskState = "queued"`).
2. Before the worker dequeues the task, thread 1 calls `Shutdown()`: under `mu_`, it sets `stopping_ = true` and swaps out `queue_` (`Shutdown1Detach`, entering `taskState = "detached"`), then releases `mu_` and cancels/notifies every detached task outside the lock (`Shutdown1Notify`).
3. **Three real-world bugs**:
   - **`DropQueuedOnShutdown`**: `Shutdown1Detach` clears the queued task and stops the worker without notifying the waiter (violates safety invariant `NoLostWaiter`).
   - **`SecondShutdownRaces`**: while thread 1 is between `Shutdown1Detach` and `Shutdown1Notify` (queue already empty under `mu_`, cancel/notify not yet finished), a concurrent second caller `Shutdown2Return` checks `stopping_` and returns early (violates safety invariant `ShutdownReturnsAfterCancel`, checked against the independent `cancelDelivered` observer).
   - **`ForgetNotifyOnCancel`**: `FaultForgetNotifyOnCancel` marks the task `"canceling"`, writes `callerResult = "canceled"`, and stops the worker without waking `waiting` (violates liveness property `CallerAlwaysCompletes`; `WaitingStutter` models any stopped-worker blocked-waiter terminal state independently of `Mutation`).
4. **Fix (split detach / out-of-lock notify + wait for pending cancellations)**: detach the queue under `mu_`, execute `CancelAndNotify()` outside `mu_` (avoiding lock-inversion deadlocks with callbacks), and guard concurrent `Shutdown()` callers so none returns until pending out-of-lock cancellations finish.

## Minimal Pseudocode

```cpp
// Buggy: drops queued task without completing the waiter
void Shutdown() {
  std::lock_guard<std::mutex> lk(mu_);
  stopping_ = true;
  queue_.clear();  // Any caller blocked in RunSync hangs forever!
}

// Fixed: detach under mu_, notify outside mu_, wait for pending cancel_done_.
// Precondition: CancelAndNotify() must return normally and must NOT re-enter Shutdown()
// on the same call stack (otherwise the thread would wait on its own undiminished canceling_).
void Shutdown() {
  std::vector<Task> dropped;
  {
    std::lock_guard<std::mutex> lk(mu_);
    stopping_ = true;
    dropped.swap(queue_);
    if (!dropped.empty()) {
      ++canceling_;  // Track out-of-lock cancel/notify in flight
    }
  }
  for (auto& task : dropped) {
    task.CancelAndNotify();  // Sets canceled result and wakes RunSync caller
  }
  if (!dropped.empty()) {
    std::lock_guard<std::mutex> lk(mu_);
    --canceling_;
    cancel_done_cv_.notify_all();
  }
  std::unique_lock<std::mutex> lk(mu_);
  cancel_done_cv_.wait(lk, [&] { return canceling_ == 0; });
}
```

## 30-Second Run

From the skill root directory:

```bash
# Formal check (expects PASS, rc=0; see printed RESULT for witness/reach counts)
bash scripts/check_tla.sh examples/executor_shutdown/ExecutorShutdown.tla

# Explore mode (expects EXPLORED, rc=4)
bash scripts/check_tla.sh --explore examples/executor_shutdown/ExecutorShutdown.tla
```

See [MAPPING.md](MAPPING.md) for variable mappings, fairness assumptions, regression unit test suggestions, and physical gaps.
