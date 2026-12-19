---- MODULE fail_stateless_misdetect ----
EXTENDS Naturals
CONSTANT Mutation
VARIABLE x

Init == x \in 0..2
Step == x' = (x + 1) % 3
Next == UNCHANGED x \/ Step

Spec1(v) == v
Chk(v) == IF Mutation = "M1" THEN v + 7 ELSE v
Inv == Spec1(x) = Chk(x)
====
