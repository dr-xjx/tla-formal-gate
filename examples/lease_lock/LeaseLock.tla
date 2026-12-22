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

(* Lease TTL expires: logical lease becomes invalid and old release enters inflight *)
Expire ==
  /\ holder # "None"
  /\ inflight' = inflight \cup {<<holder, holderTok>>}
  /\ holder' = "None"
  /\ holderTok' = 0
  /\ validOwner' = "None"
  /\ ownerTok' = 0
  /\ UNCHANGED <<nextTok, droppedStale, reacquired>>

(* Every inflight message was created by Expire, so it is always a stale release.
   Logical reference (validOwner, ownerTok) MUST remain unchanged on DelayedRelease;
   only the implementation state (holder, holderTok) reacts to the release guard. *)
DelayedRelease(c, tok) ==
  /\ <<c, tok>> \in inflight
  /\ IF Mutation = "BlindRelease"
     THEN /\ holder' = "None"
          /\ holderTok' = 0
          /\ inflight' = inflight \ {<<c, tok>>}
          /\ UNCHANGED <<nextTok, validOwner, ownerTok, droppedStale, reacquired>>
     ELSE IF Mutation = "IgnoreTokenCheck"
          THEN IF holder = c
               THEN /\ holder' = "None"
                    /\ holderTok' = 0
                    /\ inflight' = inflight \ {<<c, tok>>}
                    /\ UNCHANGED <<nextTok, validOwner, ownerTok, droppedStale, reacquired>>
               ELSE /\ droppedStale' = (droppedStale \/ (validOwner # "None"))
                    /\ inflight' = inflight \ {<<c, tok>>}
                    /\ UNCHANGED <<holder, holderTok, nextTok, validOwner, ownerTok, reacquired>>
          ELSE IF holder = c /\ holderTok = tok
               THEN /\ holder' = "None"
                    /\ holderTok' = 0
                    /\ inflight' = inflight \ {<<c, tok>>}
                    /\ UNCHANGED <<nextTok, validOwner, ownerTok, droppedStale, reacquired>>
               ELSE /\ droppedStale' = (droppedStale \/ (validOwner # "None"))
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

(* Safety: a stale release never unlocks or corrupts an active logical lease owner/token *)
NoForeignUnlock ==
  validOwner # "None" => (holder = validOwner /\ holderTok = ownerTok)

(* Safety: every delayed release token is strictly older than the active lease token *)
NoStaleTokenGrant ==
  (validOwner # "None" /\ holderTok # 0) => \A m \in inflight : m[2] < holderTok

(* Reachability: verify non-vacuous scenarios are actually explored *)
StaleReleaseDropped == droppedStale /\ validOwner # "None"
ReacquiredAfterExpiry == reacquired /\ validOwner # "None"
====
