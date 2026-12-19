---- MODULE fail_mutation_target_param ----
EXTENDS Naturals
CONSTANT Mutation
VARIABLE x
Accept(mode, value) == IF mode = "StateOnly" THEN FALSE ELSE value >= 0
Check(value) == Accept(Mutation, value)
Init == x \in {0, 1}
Next == x' = x
Safety == Check(x)
====
