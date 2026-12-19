---- MODULE pass_reach_collision_avoided ----
EXTENDS Naturals
CONSTANT Mutation
VARIABLE x
__TLA_GATE_NOT_REACH_1 == TRUE
Init == x \in {0, 1}
Next == x' = IF Mutation = "M1" THEN 5 ELSE (x + 1) % 2
Inv == (x \in {0, 1}) /\ __TLA_GATE_NOT_REACH_1
AtOne == x = 1
====
