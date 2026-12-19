---- MODULE fail_double_module ----
CONSTANT Mutation
VARIABLE x
Init == x \in {0, 1}
Next == x' = IF Mutation = "M1" THEN 2 ELSE x
Inv == x \in {0, 1}
====
---- MODULE HiddenModule ----
VARIABLE y
====
