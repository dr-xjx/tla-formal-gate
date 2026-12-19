---- MODULE fail_witness_inject_eq ----
CONSTANT Mutation
VARIABLE x
Init == x = 0
Next == x' = 1 - x /\ Mutation = Mutation
Inv == x \in {0, 1}
====
