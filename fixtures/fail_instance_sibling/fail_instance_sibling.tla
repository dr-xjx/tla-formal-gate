---- MODULE fail_instance_sibling ----
CONSTANT Mutation
VARIABLE x
S == INSTANCE SiblingMod
Init == x \in {0, 1}
Next == x' = IF Mutation = "M1" THEN 2 ELSE x
Inv == x \in {0, 1}
====
