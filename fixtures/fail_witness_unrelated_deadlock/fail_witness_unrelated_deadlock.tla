---- MODULE fail_witness_unrelated_deadlock ----
CONSTANT Mutation
VARIABLE x
Init == x = 0
Step == x = 0 /\ Mutation = "None" /\ x' = 1
Done == x = 1 /\ UNCHANGED x
Next == Step \/ Done
Inv == x \in {0, 1}
====
