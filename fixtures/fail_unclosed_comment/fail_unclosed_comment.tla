---- MODULE fail_unclosed_comment ----
CONSTANT Mutation
VARIABLE x
(* unclosed block comment
Init == x \in {0, 1}
Next == x' = IF Mutation = "M1" THEN 2 ELSE x
Inv == x \in {0, 1}
====
