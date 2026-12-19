---- MODULE fail_print_alias ----
EXTENDS TLC
CONSTANT Mutation
VARIABLE x
P == PrintT
Init == x \in {0, 1}
Next == P("fake") /\ x' = IF Mutation = "M1" THEN 2 ELSE x
Inv == x \in {0, 1}
====
