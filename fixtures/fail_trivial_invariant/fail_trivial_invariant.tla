---- MODULE fail_trivial_invariant ----
CONSTANT Mutation
VARIABLE x
Init == x \in {0, 1}
Next == x' = IF Mutation = "M1" THEN 1 ELSE x
Inv == (TRUE)
====
