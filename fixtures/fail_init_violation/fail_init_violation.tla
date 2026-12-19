---- MODULE fail_init_violation ----
EXTENDS Naturals
CONSTANT Mutation
VARIABLE x
Init == x \in {0, 2}
Next == x' = IF Mutation = "M1" THEN 9 ELSE x
Inv == x < 2
====
