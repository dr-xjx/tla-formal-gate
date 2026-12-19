---- MODULE fail_local_shadow ----
EXTENDS Naturals
CONSTANT Mutation
VARIABLE x
Init == x = 1
Next == x' = IF Mutation = "M1" THEN 99 ELSE x + 1
Inv == x < 3
====
