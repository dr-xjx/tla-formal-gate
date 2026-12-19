---- MODULE pass_single_state_universal ----
EXTENDS Naturals
CONSTANT Mutation
VARIABLE ok

Init == ok = TRUE
Next == ok' = IF Mutation = "M1" THEN FALSE ELSE TRUE
UniversalProp == ok /\ (\A n \in 0..20 : (n * (n + 1)) % 2 = 0)
====
