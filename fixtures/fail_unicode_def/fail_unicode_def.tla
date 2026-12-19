---- MODULE fail_unicode_def ----
CONSTANT Mutation
VARIABLE x
Init ≜ x \in (IF Mutation = "None" THEN {0} ELSE {5})
Next == x' = x
Inv == x = 0
====
