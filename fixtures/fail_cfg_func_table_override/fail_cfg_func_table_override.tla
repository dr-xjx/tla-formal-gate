---- MODULE fail_cfg_func_table_override ----
CONSTANT Mutation, F
VARIABLE x
Init == x \in {0, 1}
Next == x' = IF Mutation = "M1" THEN 2 ELSE F[x]
Inv == x \in {0, 1}
====
