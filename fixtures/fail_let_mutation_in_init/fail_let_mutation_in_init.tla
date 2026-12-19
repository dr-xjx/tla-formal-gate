---- MODULE fail_let_mutation_in_init ----
CONSTANT Mutation
VARIABLE x
Mode ==
    Mutation
InitialValue ==
    LET SelectValue(m) ==
            IF m = "Unbounded" THEN 5 ELSE 0
    IN SelectValue(Mode)
Init == x = InitialValue
Next == x' = x
Inv == x = 0
====
