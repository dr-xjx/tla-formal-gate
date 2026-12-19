---- MODULE fail_cfg_nodeadlock_without_property ----
CONSTANT Mutation
VARIABLE x
Init == x = 0
Next == x = 0 /\ x' = IF Mutation = "M1" THEN 2 ELSE 1
Inv == x \in {0, 1}
====
