---- MODULE fail_cfg_bool_constant_target ----
CONSTANT Mutation, Check
VARIABLE x
Init == x \in {0, 1}
Next == x' = IF Mutation = "M1" THEN 2 ELSE x
Inv == Check /\ x \in {0, 1}
====
