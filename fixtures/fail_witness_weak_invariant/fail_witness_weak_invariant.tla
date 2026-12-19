---- MODULE fail_witness_weak_invariant ----
EXTENDS Naturals
CONSTANT Mutation
VARIABLE x
Init == x \in {0, 1}
Next == x' = IF Mutation = "M1" THEN 2 ELSE x
WeakInv == x >= 0
====
