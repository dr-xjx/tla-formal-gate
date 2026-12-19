---- MODULE fail_vacuous_init ----
CONSTANT Mutation
VARIABLE x
Init == (x = 0) /\ FALSE
Next == x' = IF Mutation = "M1" THEN 1 ELSE x
Inv == x = 0
====
