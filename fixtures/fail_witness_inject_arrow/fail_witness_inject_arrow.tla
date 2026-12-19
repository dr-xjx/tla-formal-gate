---- MODULE fail_witness_inject_arrow ----
CONSTANT Mutation
VARIABLE x
Init == x = 0
Next == x' = 1 - x /\ Mutation = Mutation
Bad == x = 7
Inv == x \in {0, 1}
====
