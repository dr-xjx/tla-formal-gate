---- MODULE fail_mutation_reach_lambda ----
EXTENDS Naturals
CONSTANT Mutation
VARIABLE x
Apply(Op(_), value) == Op(value)
Reached == Apply(LAMBDA mode : mode = "Unbounded", Mutation)
Init == x \in {0, 1}
Next == x' = IF Mutation = "M1" THEN 5 ELSE x
Inv == x \in {0, 1}
====
