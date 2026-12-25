(* Bounded external registry quota and owner-lifetime deferred cleanup (pure ASCII) *)
---- MODULE BoundedRegistry ----
EXTENDS Naturals, FiniteSets

CONSTANT Mutation, DefaultSlots
Objects == {"o1", "o2", "o3"}

VARIABLES
  ctxState,
  cap,
  registered,
  deferred,
  ownerFreed,
  cacheDestroyed,
  opAttempted,
  opSucceeded,
  opFailed,
  uafUnreg

vars == <<ctxState, cap, registered, deferred, ownerFreed,
          cacheDestroyed, opAttempted, opSucceeded, opFailed, uafUnreg>>

Init ==
  /\ ctxState = "uninit"
  /\ cap = 0
  /\ registered = {}
  /\ deferred = {}
  /\ ownerFreed = [o \in Objects |-> FALSE]
  /\ cacheDestroyed = FALSE
  /\ opAttempted = FALSE
  /\ opSucceeded = FALSE
  /\ opFailed = FALSE
  /\ uafUnreg = [o \in Objects |-> FALSE]

(* Context creation: default small cap (DefaultSlots < |Objects|) vs sized cap *)
InitContext ==
  /\ ctxState = "uninit"
  /\ ~cacheDestroyed
  /\ IF Mutation = "IgnoreCapacityDefault"
     THEN cap' = DefaultSlots
     ELSE cap' = Cardinality(Objects)
  /\ ctxState' = "ready"
  /\ UNCHANGED <<registered, deferred, ownerFreed, cacheDestroyed,
                 opAttempted, opSucceeded, opFailed, uafUnreg>>

(* Register an object into bounded handle registry; track overflow as op failure *)
RegisterObj(o) ==
  /\ ctxState = "ready"
  /\ ~cacheDestroyed
  /\ ~ownerFreed[o]
  /\ o \notin registered
  /\ IF Cardinality(registered) < cap
     THEN /\ registered' = registered \cup {o}
          /\ opAttempted' = opAttempted
          /\ opFailed' = opFailed
     ELSE /\ registered' = registered
          /\ opAttempted' = TRUE
          /\ opFailed' = TRUE
  /\ UNCHANGED <<ctxState, cap, deferred, ownerFreed, cacheDestroyed,
                 opSucceeded, uafUnreg>>

(* Abnormal path: temp/async wait failure defers unregistration until cache teardown *)
DeferCleanup(o) ==
  /\ ctxState = "ready"
  /\ ~cacheDestroyed
  /\ ~ownerFreed[o]
  /\ o \in registered
  /\ o \notin deferred
  /\ deferred' = deferred \cup {o}
  /\ UNCHANGED <<ctxState, cap, registered, ownerFreed, cacheDestroyed,
                 opAttempted, opSucceeded, opFailed, uafUnreg>>

(* Normal composed operation: scoped to success reachability once all required objects are registered *)
RunCompose ==
  /\ ctxState = "ready"
  /\ ~cacheDestroyed
  /\ \A o \in Objects : ~ownerFreed[o]
  /\ \A o \in Objects : o \in registered
  /\ opAttempted' = TRUE
  /\ opSucceeded' = TRUE
  /\ UNCHANGED <<ctxState, cap, registered, deferred, ownerFreed,
                 cacheDestroyed, opFailed, uafUnreg>>

(* Owner releases object; fix sync-unregisters before freeing *)
OwnerFree(o) ==
  /\ ctxState = "ready"
  /\ ~ownerFreed[o]
  /\ IF Mutation = "OwnerFreesBeforeUnreg"
     THEN /\ ownerFreed' = [ownerFreed EXCEPT ![o] = TRUE]
          /\ UNCHANGED <<registered, deferred>>
     ELSE /\ registered' = registered \ {o}
          /\ deferred' = deferred \ {o}
          /\ ownerFreed' = [ownerFreed EXCEPT ![o] = TRUE]
  /\ UNCHANGED <<ctxState, cap, cacheDestroyed, opAttempted,
                 opSucceeded, opFailed, uafUnreg>>

(* Cache destructor unregisters every retained handle; observe UAF if owner already freed *)
CacheDestroy ==
  /\ ctxState = "ready"
  /\ ~cacheDestroyed
  /\ cacheDestroyed' = TRUE
  /\ uafUnreg' = [o \in Objects |->
       uafUnreg[o] \/ (o \in registered /\ ownerFreed[o])]
  /\ registered' = {}
  /\ deferred' = {}
  /\ UNCHANGED <<ctxState, cap, ownerFreed, opAttempted, opSucceeded, opFailed>>

Done ==
  /\ cacheDestroyed
  /\ \A o \in Objects : ownerFreed[o]
  /\ UNCHANGED vars

Next ==
  \/ InitContext
  \/ \E o \in Objects : RegisterObj(o) \/ DeferCleanup(o) \/ OwnerFree(o)
  \/ RunCompose
  \/ CacheDestroy
  \/ Done

Spec == Init /\ [][Next]_vars

(* Safety 1: ready context never silently fails registration due to undersized quota *)
NoSilentFullFailure ==
  (ctxState = "ready" /\ opAttempted) => ~opFailed

(* Safety 2: cache never unregisters a handle after its owner already freed it *)
NoOpAfterOwnerFree ==
  \A o \in Objects : ~uafUnreg[o]

(* Safety 3: retained count never exceeds configured capacity *)
WithinConfiguredCap ==
  Cardinality(registered) <= cap

(* Reachability: normal success and abnormal defer path are both reachable *)
ReachedComposeOk == opSucceeded
ReachedDeferredRetain == deferred # {}
ReachedSafeTeardown == cacheDestroyed /\ (\A o \in Objects : ownerFreed[o] => ~uafUnreg[o])
====
