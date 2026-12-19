---- MODULE fail_print_forgery ----
EXTENDS TLC
CONSTANT Mutation
VARIABLE x
Init == x \in {0, 1}
Next == PrintT("fake") /\ x' = IF Mutation = "M1" THEN 2 ELSE x
Inv == x \in {0, 1}
====
