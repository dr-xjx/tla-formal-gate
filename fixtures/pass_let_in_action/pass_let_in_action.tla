---- MODULE pass_let_in_action ----
EXTENDS Naturals
CONSTANT Mutation
VARIABLE x
Init == x = 0
Next == LET nxt == IF Mutation = "M1" THEN 5 ELSE (x + 1) % 2 IN x' = nxt
Inv == x \in {0, 1}
AtOne == x = 1
====
