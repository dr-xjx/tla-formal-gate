---- MODULE fail_sany_error ----
CONSTANT Mutation
VARIABLE x
Init == x = UndefinedSymbol
Next == x' = IF Mutation = "M1" THEN 2 ELSE x
Inv == x = 0
====
