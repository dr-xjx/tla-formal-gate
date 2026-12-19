---- MODULE fail_cfg_constraint_pruning ----
EXTENDS Naturals
CONSTANT Mutation
VARIABLE x
Init == x = 0
Next == x < 3 /\ x' = IF Mutation = "M1" THEN 9 ELSE x + 1
C == x <= 1
Inv == x < 3
====
