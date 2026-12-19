---- MODULE fail_unreached_antecedent ----
EXTENDS Naturals
CONSTANT Mutation
VARIABLE x
Init == x \in {0, 1}
Next == x' = IF Mutation = "M1" THEN 5 ELSE x
Inv == x < 2
UnreachedAntecedent == x = 3
====
