---- MODULE fail_constant_level_invariant ----
EXTENDS Naturals
CONSTANT Mutation
VARIABLE x
Init == x \in {0, 1}
Next == x' = IF Mutation = "M1" THEN 2 ELSE x
ConstInv == \A y \in {0, 1} : y >= 0
====
