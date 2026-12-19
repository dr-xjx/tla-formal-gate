(* Stateless equivalence / pure discrete property template (pure ASCII) *)
---- MODULE stateless_equiv ----

EXTENDS Naturals
CONSTANT Mutation
VARIABLES n, i, k

Init ==
  /\ n \in 1..6
  /\ i \in 0..(n - 1)
  /\ k \in 0..(n - 1)

Next == UNCHANGED <<n, i, k>>

Impl(nn, ii, kk) ==
  IF Mutation = "OffByOne"
  THEN IF ii + kk > nn THEN ii + kk - nn ELSE ii + kk
  ELSE IF ii + kk >= nn THEN ii + kk - nn ELSE ii + kk

Ref(nn, ii, kk) == (ii + kk) % nn

Equiv == Impl(n, i, k) = Ref(n, i, k)
WrapCase == i + k >= n
====
