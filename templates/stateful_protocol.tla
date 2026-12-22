(* Stateful protocol / lifecycle gate template (pure ASCII) *)
---- MODULE stateful_protocol ----
EXTENDS Naturals
CONSTANT Mutation
VARIABLES state, active_workers, stop_req, ever_stopped

vars == <<state, active_workers, stop_req, ever_stopped>>

Init ==
  /\ state = "idle"
  /\ active_workers = 0
  /\ stop_req = FALSE
  /\ ever_stopped = FALSE

StartCAS ==
  IF Mutation = "LateStartReopens"
  THEN /\ state \in {"idle", "stopped"}
       /\ state' = "running"
       /\ active_workers' = 1
       /\ UNCHANGED <<stop_req, ever_stopped>>
  ELSE /\ state = "idle"
       /\ state' = "running"
       /\ active_workers' = IF Mutation = "DoubleWorker" THEN 2 ELSE 1
       /\ UNCHANGED <<stop_req, ever_stopped>>

RequestStop ==
  /\ state = "running"
  /\ ~stop_req
  /\ stop_req' = TRUE
  /\ UNCHANGED <<state, active_workers, ever_stopped>>

WorkerExit ==
  /\ state = "running"
  /\ active_workers > 0
  /\ state' = "stopped"
  /\ active_workers' = 0
  /\ ever_stopped' = TRUE
  /\ UNCHANGED stop_req

FaultAbortToIdle ==
  /\ state = "running"
  /\ stop_req
  /\ Mutation = "NeverStops"
  /\ state' = "idle"
  /\ active_workers' = 0
  /\ UNCHANGED <<stop_req, ever_stopped>>

(* Terminal self-loop (stuttering) while in stopped state *)
StoppedStutter ==
  /\ state = "stopped"
  /\ UNCHANGED vars

Next ==
  \/ StartCAS
  \/ RequestStop
  \/ (Mutation # "NeverStops" /\ WorkerExit)
  \/ FaultAbortToIdle
  \/ StoppedStutter

Spec == Init /\ [][Next]_vars /\ WF_vars(WorkerExit)

StoppedSticky == ever_stopped => (state = "stopped")
WorkerBound == active_workers \in {0, 1}
Terminates == [](stop_req => <>(state = "stopped"))
StoppedAfterRequest == ever_stopped /\ (state = "stopped") /\ stop_req
====
