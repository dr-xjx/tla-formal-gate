---- MODULE fail_witness_controls_property ----
CONSTANT Mutation
VARIABLE x
Init == x \in {0, 1}
Next == x' = x
Inv == (Mutation = "None") /\ (x \in {0, 1})
====
