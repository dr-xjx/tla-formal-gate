(* Distributed / concurrent lease lock with fencing token (pure ASCII) *)
---- MODULE LeaseLock ----
EXTENDS Naturals
CONSTANT Mutation, MaxTok
VARIABLES holder, holderTok, nextTok, validOwner, ownerTok, inflight, droppedStale, reacquired

vars == <<holder, holderTok, nextTok, validOwner, ownerTok, inflight, droppedStale, reacquired>>
Clients == {"A", "B"}

Init ==
  /\ holder = "None"
  /\ holderTok = 0
  /\ nextTok = 1
  /\ validOwner = "None"
  /\ ownerTok = 0
  /\ inflight = {}
  /\ droppedStale = FALSE
  /\ reacquired = FALSE

Acquire(c) ==
  /\ holder = "None"
  /\ nextTok <= MaxTok
  /\ holder' = c
  /\ holderTok' = nextTok
  /\ validOwner' = c
  /\ ownerTok' = nextTok
  /\ nextTok' = IF Mutation = "NoTokenIncrement" THEN nextTok ELSE nextTok + 1
  /\ reacquired' = (reacquired \/ (\E m \in inflight : m[1] = c))
  /\ UNCHANGED <<inflight, droppedStale>>

Expire ==
  /\ holder # "None"
  /\ inflight' = inflight \cup {<<holder, holderTok>>}
  /\ holder' = "None"
  /\ validOwner' = "None"
  /\ ownerTok' = 0
  /\ UNCHANGED <<holderTok, nextTok, droppedStale, reacquired>>

DelayedRelease(c, tok) ==
  /\ <<c, tok>> \in inflight
  /\ IF Mutation = "BlindRelease"
     THEN /\ holder' = "None"
          /\ inflight' = inflight \ {<<c, tok>>}
          /\ UNCHANGED <<holderTok, nextTok, validOwner, ownerTok, droppedStale, reacquired>>
     ELSE IF holder = c /\ holderTok = tok
          THEN /\ holder' = "None"
               /\ validOwner' = "None"
               /\ ownerTok' = 0
               /\ inflight' = inflight \ {<<c, tok>>}
               /\ UNCHANGED <<holderTok, nextTok, droppedStale, reacquired>>
          ELSE /\ droppedStale' = (droppedStale \/ (holder # "None"))
               /\ inflight' = inflight \ {<<c, tok>>}
               /\ UNCHANGED <<holder, holderTok, nextTok, validOwner, ownerTok, reacquired>>

Done ==
  /\ holder = "None"
  /\ nextTok > MaxTok
  /\ inflight = {}
  /\ UNCHANGED vars

Next ==
  \/ (\E c \in Clients : Acquire(c))
  \/ Expire
  \/ (\E m \in inflight : DelayedRelease(m[1], m[2]))
  \/ Done

Spec == Init /\ [][Next]_vars

(* Safety: a stale release never unlocks another active lease holder *)
NoForeignUnlock == validOwner # "None" => holder = validOwner

(* Safety: every delayed release token is strictly older than the active lease token *)
NoStaleTokenGrant ==
  (validOwner # "None" /\ holderTok # 0) => \A m \in inflight : m[2] < holderTok

(* Reachability: verify non-vacuous scenarios are actually explored *)
StaleReleaseDropped == droppedStale /\ validOwner # "None"
ReacquiredAfterExpiry == reacquired /\ validOwner # "None"
====
