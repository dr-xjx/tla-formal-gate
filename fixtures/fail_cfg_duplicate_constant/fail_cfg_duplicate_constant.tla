---- MODULE fail_cfg_duplicate_constant ----
CONSTANT Mutation, K
VARIABLE x
Init == x \in {0, K}
Next == x' = IF Mutation = "M1" THEN 9 ELSE x
Inv == x \in {0, K}
====
