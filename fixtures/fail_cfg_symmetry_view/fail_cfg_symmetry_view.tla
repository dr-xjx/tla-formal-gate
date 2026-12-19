---- MODULE fail_cfg_symmetry_view ----
EXTENDS TLC
CONSTANT Mutation, Nodes
VARIABLE x
Init == x \in Nodes
Next == x' = IF Mutation = "M1" THEN "bad" ELSE x
Sym == Permutations(Nodes)
Inv == x \in Nodes
====
