(* Single-thread synchronous offload executor shutdown model (pure ASCII) *)
---- MODULE ExecutorShutdown ----
EXTENDS Naturals
CONSTANT Mutation
VARIABLES taskState, waiting, shuttingDown, callerResult, workerStopped

vars == <<taskState, waiting, shuttingDown, callerResult, workerStopped>>

Init ==
  /\ taskState = "idle"
  /\ waiting = FALSE
  /\ shuttingDown = FALSE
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
  /\ UNCHANGED <<shuttingDown, callerResult, workerStopped>>

(* Worker picks up and executes a queued task *)
WorkerTake ==
  /\ taskState = "queued"
  /\ ~workerStopped
  /\ taskState' = "running"
  /\ UNCHANGED <<waiting, shuttingDown, callerResult, workerStopped>>

(* Worker finishes a running task and wakes the waiting caller *)
WorkerFinish ==
  /\ taskState = "running"
  /\ ~workerStopped
  /\ taskState' = "done"
  /\ waiting' = FALSE
  /\ callerResult' = "done"
  /\ UNCHANGED <<shuttingDown, workerStopped>>

(* Shutdown arrives concurrently with SubmitSync / queued task *)
Shutdown ==
  /\ ~shuttingDown
  /\ shuttingDown' = TRUE
  /\ IF taskState = "queued"
     THEN IF Mutation = "DropQueuedOnShutdown"
          THEN /\ taskState' = "dropped"
               /\ workerStopped' = TRUE
               /\ UNCHANGED <<waiting, callerResult>>
          ELSE IF Mutation = "ForgetNotifyOnCancel"
               THEN /\ taskState' = "canceling"
                    /\ workerStopped' = TRUE
                    /\ UNCHANGED <<waiting, callerResult>>
               ELSE /\ taskState' = "canceled"
                    /\ waiting' = FALSE
                    /\ callerResult' = "canceled"
                    /\ workerStopped' = TRUE
     ELSE /\ workerStopped' = (taskState = "idle")
          /\ UNCHANGED <<taskState, waiting, callerResult>>

(* After a running task finishes during shutdown, worker exits cleanly *)
WorkerStopAfterDone ==
  /\ shuttingDown
  /\ taskState = "done"
  /\ ~workerStopped
  /\ workerStopped' = TRUE
  /\ UNCHANGED <<taskState, waiting, shuttingDown, callerResult>>

(* Benign stuttering only in true terminal states; in buggy canceling state the caller stays blocked *)
Done ==
  /\ ~waiting
  /\ (shuttingDown \/ callerResult # "none")
  /\ (taskState \in {"done", "canceled"} \/ (taskState = "idle" /\ shuttingDown))
  /\ UNCHANGED vars

CallerBlocked ==
  /\ Mutation = "ForgetNotifyOnCancel"
  /\ taskState = "canceling"
  /\ waiting
  /\ UNCHANGED vars

Next ==
  \/ SubmitSync
  \/ WorkerTake
  \/ WorkerFinish
  \/ Shutdown
  \/ WorkerStopAfterDone
  \/ Done
  \/ CallerBlocked

(* Fairness applies only to healthy worker progress, never to buggy drop *)
Spec ==
  /\ Init
  /\ [][Next]_vars
  /\ WF_vars(WorkerTake)
  /\ WF_vars(WorkerFinish)
  /\ WF_vars(WorkerStopAfterDone)

(* Safety: a waiting caller must never have its queued task silently dropped *)
NoLostWaiter == waiting => taskState # "dropped"

(* Liveness: every caller blocked in RunSync eventually wakes up *)
CallerAlwaysCompletes == [](waiting => <>~waiting)

(* Reachability predicates *)
CanceledWhileWaiting == waiting = FALSE /\ callerResult = "canceled" /\ shuttingDown
CompletedNormally == waiting = FALSE /\ callerResult = "done"
====
