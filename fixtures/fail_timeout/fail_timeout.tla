---- MODULE fail_timeout ----
EXTENDS Naturals, Sequences
CONSTANT Mutation
VARIABLES s
Init == s \in [1..8 -> 1..10]
Next == s' = IF Mutation = "M1" THEN [i \in 1..8 |-> 99] ELSE s
Inv == s[1] \in 1..10
====
