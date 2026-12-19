---- MODULE fail_infix_op_def ----
CONSTANT Mutation
VARIABLE x
a \oplus b == a = b
Init == x \in {0, 1}
Next == x' = IF Mutation = "M1" THEN 2 ELSE x
Inv == x \oplus x
====
