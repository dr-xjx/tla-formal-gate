(* Single-thread synchronous offload executor shutdown model (pure ASCII) *)
---- MODULE ExecutorShutdown ----
EXTENDS Naturals
CONSTANT Mutation
VARIABLES taskState, waiting, shuttingDown, s1, s2, everDetached, cancelDelivered, callerResult, workerStopped

vars == <<taskState, waiting, shuttingDown, s1, s2, everDetached, cancelDelivered, callerResult, workerStopped>>

Init ==
  /\ taskState = "idle"
  /\ waiting = FALSE
  /\ shuttingDown = FALSE
  /\ s1 = "idle"
  /\ s2 = "idle"
  /\ everDetached = FALSE
  /\ cancelDelivered = FALSE
  /\ callerResult = "none"
  /\ workerStopped = FALSE

(* Caller submits one task synchronously and blocks until notified *)
SubmitSync ==
  /\ taskState = "idle"
  /\ ~shuttingDown
  /\ ~waiting
  /\ callerResult = "none"
  /\ taskState' = "queued"
  /\ waiting' = TRUE
  /\ UNCHANGED <<shuttingDown, s1, s2, everDetached, cancelDelivered, callerResult, workerStopped>>

(* Worker picks up and executes a queued task *)
WorkerTake ==
  /\ taskState = "queued"
  /\ ~workerStopped
  /\ taskState' = "running"
  /\ UNCHANGED <<waiting, shuttingDown, s1, s2, everDetached, cancelDelivered, callerResult, workerStopped>>

(* Worker finishes a running task and wakes the waiting caller *)
WorkerFinish ==
  /\ taskState = "running"
  /\ ~workerStopped
  /\ taskState' = "done"
  /\ waiting' = FALSE
  /\ callerResult' = "done"
  /\ UNCHANGED <<shuttingDown, s1, s2, everDetached, cancelDelivered, workerStopped>>

(* Phase 1 (under mutex): first Shutdown sets stopping_ and detaches queued task *)
Shutdown1Detach ==
  /\ ~shuttingDown
  /\ s1 = "idle"
  /\ shuttingDown' = TRUE
  /\ IF taskState = "queued"
     THEN IF Mutation = "DropQueuedOnShutdown"
          THEN /\ taskState' = "dropped"
               /\ s1' = "done"
               /\ everDetached' = TRUE
               /\ workerStopped' = TRUE
               /\ UNCHANGED <<waiting, s2, cancelDelivered, callerResult>>
          ELSE /\ taskState' = "detached"
               /\ s1' = "detached"
               /\ everDetached' = TRUE
               /\ UNCHANGED <<waiting, s2, cancelDelivered, callerResult, workerStopped>>
     ELSE /\ s1' = "done"
          /\ workerStopped' = (taskState = "idle")
          /\ UNCHANGED <<taskState, waiting, s2, everDetached, cancelDelivered, callerResult>>

(* Phase 2 (outside mutex): healthy cancel and notify for detached task *)
Shutdown1Notify ==
  /\ s1 = "detached"
  /\ taskState = "detached"
  /\ taskState' = "canceled"
  /\ waiting' = FALSE
  /\ cancelDelivered' = TRUE
  /\ callerResult' = "canceled"
  /\ s1' = "done"
  /\ workerStopped' = TRUE
  /\ UNCHANGED <<shuttingDown, s2, everDetached>>

(* Buggy Phase 2: writes canceled state/result and stops worker, but forgets to wake waiter *)
FaultForgetNotifyOnCancel ==
  /\ Mutation = "ForgetNotifyOnCancel"
  /\ s1 = "detached"
  /\ taskState = "detached"
  /\ taskState' = "canceling"
  /\ callerResult' = "canceled"
  /\ s1' = "done"
  /\ workerStopped' = TRUE
  /\ UNCHANGED <<waiting, shuttingDown, s2, everDetached, cancelDelivered>>

(* Concurrent second Shutdown caller arriving after stopping_ is set.
   Safe design waits until out-of-lock cancel/notify finishes (taskState # "detached").
   Buggy design only checks stopping_ and empty queue under mutex, returning early. *)
Shutdown2Return ==
  /\ shuttingDown
  /\ s2 = "idle"
  /\ IF Mutation = "SecondShutdownRaces"
     THEN /\ s2' = "done"
          /\ UNCHANGED <<taskState, waiting, shuttingDown, s1, everDetached, cancelDelivered, callerResult, workerStopped>>
     ELSE /\ taskState # "detached"
          /\ s2' = "done"
          /\ UNCHANGED <<taskState, waiting, shuttingDown, s1, everDetached, cancelDelivered, callerResult, workerStopped>>

(* After a running task finishes during shutdown, worker exits cleanly *)
WorkerStopAfterDone ==
  /\ shuttingDown
  /\ taskState = "done"
  /\ ~workerStopped
  /\ workerStopped' = TRUE
  /\ UNCHANGED <<taskState, waiting, shuttingDown, s1, s2, everDetached, cancelDelivered, callerResult>>

(* Benign stuttering only in true terminal states *)
Done ==
  /\ ~waiting
  /\ (shuttingDown \/ callerResult # "none")
  /\ s1 \in {"idle", "done"}
  /\ (taskState \in {"done", "canceled"} \/ (taskState = "idle" /\ shuttingDown))
  /\ UNCHANGED vars

(* Physical waiting stutter (independent of Mutation): worker exited while caller still waits *)
WaitingStutter ==
  /\ waiting
  /\ workerStopped
  /\ UNCHANGED vars

Next ==
  \/ SubmitSync
  \/ WorkerTake
  \/ WorkerFinish
  \/ Shutdown1Detach
  \/ (Mutation # "ForgetNotifyOnCancel" /\ Shutdown1Notify)
  \/ FaultForgetNotifyOnCancel
  \/ Shutdown2Return
  \/ WorkerStopAfterDone
  \/ Done
  \/ WaitingStutter

(* Fairness applies only to healthy progress (never to bugs or Shutdown arrival) *)
Spec ==
  /\ Init
  /\ [][Next]_vars
  /\ WF_vars(WorkerTake)
  /\ WF_vars(WorkerFinish)
  /\ WF_vars(Shutdown1Notify)
  /\ WF_vars(WorkerStopAfterDone)

(* Safety 1: a waiting caller must never have its queued task silently dropped *)
NoLostWaiter == waiting => taskState # "dropped"

(* Safety 2 (independent delivery observer): if Shutdown detached a queued task,
   a concurrent second Shutdown must not return until cancel/notify was actually delivered *)
ShutdownReturnsAfterCancel == (s2 = "done" /\ everDetached) => cancelDelivered

(* Liveness: every caller blocked in RunSync eventually wakes up *)
CallerAlwaysCompletes == [](waiting => <>~waiting)

(* Reachability predicates *)
CanceledWhileWaiting == ~waiting /\ callerResult = "canceled" /\ shuttingDown /\ s1 = "done" /\ cancelDelivered
SecondShutdownAfterCancel == s2 = "done" /\ callerResult = "canceled" /\ ~waiting /\ cancelDelivered
CompletedNormally == ~waiting /\ callerResult = "done"
====
