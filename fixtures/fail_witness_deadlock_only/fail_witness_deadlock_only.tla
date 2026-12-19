---- MODULE fail_witness_deadlock_only ----
CONSTANT Mutation
VARIABLE x
Init == x = 0
Next == Mutation = "None" /\ x' = 1 - x
Inv == x = x
====
