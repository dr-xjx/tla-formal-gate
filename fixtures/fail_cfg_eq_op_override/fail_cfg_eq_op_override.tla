---- MODULE fail_cfg_eq_op_override ----
CONSTANT Mutation
VARIABLE x
Good == x = 99
Init == x \in {0, 1}
Next == x' = IF Mutation = "M1" THEN 2 ELSE x
Inv == Good
====
