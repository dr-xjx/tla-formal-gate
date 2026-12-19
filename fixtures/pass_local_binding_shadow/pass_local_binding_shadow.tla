---- MODULE pass_local_binding_shadow ----
EXTENDS Naturals
CONSTANT Mutation
VARIABLE x
Init == x = 0
Next == LET tmp == (IF Mutation = "M1" THEN 5 ELSE (x + 1) % 2) IN x' = tmp
Inv == LET tmp == 1 IN x \in {0, tmp}
====
