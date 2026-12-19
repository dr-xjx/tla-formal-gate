---- MODULE fail_cfg_arrow_override ----
CONSTANT Mutation
VARIABLE x
Init == x \in {0, 1}
Next == x' = IF Mutation = "M1" THEN 2 ELSE x
AlwaysTrue == TRUE
Inv == x = 99
====
