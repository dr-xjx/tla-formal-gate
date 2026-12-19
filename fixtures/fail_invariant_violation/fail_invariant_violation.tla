---- MODULE fail_invariant_violation ----
EXTENDS Naturals
CONSTANT Mutation
VARIABLE x
Init == x = 0
Next == x' = IF Mutation = "M1" THEN 0 ELSE x + 1
Inv == x < 2
====
