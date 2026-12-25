(* Cross-class callback dual-lock ABBA deadlock prevention (pure ASCII) *)
---- MODULE CallbackDualLock ----
EXTENDS Naturals

CONSTANT Mutation

VARIABLES
  aggLock,
  modLock,
  pc1,
  pc2,
  cbRan

vars == <<aggLock, modLock, pc1, pc2, cbRan>>

Init ==
  /\ aggLock = "None"
  /\ modLock = "None"
  /\ pc1 = "idle"
  /\ pc2 = "idle"
  /\ cbRan = FALSE

(* Thread 1: Registration path (Module -> Base -> Aggregator) *)
T1_LockMod ==
  /\ pc1 = "idle"
  /\ modLock = "None"
  /\ modLock' = "T1"
  /\ pc1' = "hold_mod"
  /\ UNCHANGED <<aggLock, pc2, cbRan>>

T1_LockAgg ==
  /\ pc1 = "hold_mod"
  /\ aggLock = "None"
  /\ aggLock' = "T1"
  /\ pc1' = "hold_both"
  /\ UNCHANGED <<modLock, pc2, cbRan>>

T1_ReleaseAll ==
  /\ pc1 = "hold_both"
  /\ aggLock = "T1"
  /\ modLock = "T1"
  /\ aggLock' = "None"
  /\ modLock' = "None"
  /\ pc1' = "done"
  /\ UNCHANGED <<pc2, cbRan>>

(* Thread 2: Packet event path (Aggregator -> Module callback) *)
T2_LockAgg ==
  /\ pc2 = "idle"
  /\ aggLock = "None"
  /\ aggLock' = "T2"
  /\ pc2' = "hold_agg"
  /\ UNCHANGED <<modLock, pc1, cbRan>>

T2_EnterCallback ==
  /\ pc2 = "hold_agg"
  /\ aggLock = "T2"
  /\ IF Mutation = "HoldLockAcrossCallback"
     THEN /\ pc2' = "in_cb_locked"
          /\ UNCHANGED aggLock
     ELSE /\ aggLock' = "None"
          /\ pc2' = "in_cb_unlocked"
  /\ UNCHANGED <<modLock, pc1, cbRan>>

T2_CbLockMod ==
  /\ pc2 \in {"in_cb_locked", "in_cb_unlocked"}
  /\ modLock = "None"
  /\ modLock' = "T2"
  /\ pc2' = "cb_done"
  /\ cbRan' = TRUE
  /\ UNCHANGED <<aggLock, pc1>>

T2_CbRelease ==
  /\ pc2 = "cb_done"
  /\ modLock = "T2"
  /\ modLock' = "None"
  /\ aggLock' = IF aggLock = "T2" THEN "None" ELSE aggLock
  /\ pc2' = "done"
  /\ UNCHANGED <<pc1, cbRan>>

Done ==
  /\ pc1 = "done"
  /\ pc2 = "done"
  /\ aggLock = "None"
  /\ modLock = "None"
  /\ UNCHANGED vars

Next ==
  \/ T1_LockMod
  \/ T1_LockAgg
  \/ T1_ReleaseAll
  \/ T2_LockAgg
  \/ T2_EnterCallback
  \/ T2_CbLockMod
  \/ T2_CbRelease
  \/ Done

Spec == Init /\ [][Next]_vars

(* Safety: no opposite-order wait cycle (ABBA) *)
NoLockInversion ==
  ~(modLock = "T1" /\ pc1 = "hold_mod" /\ aggLock = "T2" /\
    (pc2 = "in_cb_locked" \/ pc2 = "in_cb_unlocked"))

(* Reachability *)
ReachedBothDone == pc1 = "done" /\ pc2 = "done"
ReachedCallbackRan == cbRan
====
