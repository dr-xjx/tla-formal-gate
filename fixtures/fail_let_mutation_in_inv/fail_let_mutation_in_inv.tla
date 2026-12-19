---- MODULE fail_let_mutation_in_inv ----
CONSTANT Mutation
VARIABLE x
Init == x \in {0, 1}
Next == x' = x
Inv == LET ok == (Mutation = "None") IN ok /\ (x \in {0, 1})
====
