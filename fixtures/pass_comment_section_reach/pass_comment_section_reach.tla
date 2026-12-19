---- MODULE pass_comment_section_reach ----
EXTENDS Naturals
CONSTANT Mutation
VARIABLE x
\* ======== section: spec ========
Init == x = 0
Next == x' = IF Mutation = "M1" THEN 5 ELSE (x + 1) % 2
Inv == x \in {0, 1}
AtOne == x = 1
====
