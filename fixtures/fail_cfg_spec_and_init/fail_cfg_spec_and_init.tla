---- MODULE fail_cfg_spec_and_init ----
CONSTANT Mutation
VARIABLE x
vars == <<x>>
Init == x \in {0, 1}
Next == x' = IF Mutation = "M1" THEN 2 ELSE x
Spec == Init /\ [][Next]_vars
Inv == x \in {0, 1}
====
