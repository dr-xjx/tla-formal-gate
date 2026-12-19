---- MODULE fail_witness_shallow_deadlock ----
EXTENDS Naturals
CONSTANT Mutation
VARIABLE x
Init == x = 0
Next ==
  \/ (Mutation = "Kill" /\ x = 99 /\ x' = x)
  \/ (Mutation = "BadInv" /\ x' = 9)
  \/ (Mutation = "None" /\ x' = 1 - x)
Inv == x \in {0, 1}
====
