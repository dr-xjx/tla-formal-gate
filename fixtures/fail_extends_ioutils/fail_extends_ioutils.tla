---- MODULE fail_extends_ioutils ----
EXTENDS Naturals, IOUtils
CONSTANT Mutation
VARIABLE x
Init == x \in {0, 1}
Next == x' = IF Mutation = "M1" THEN 2 ELSE x
Inv == x \in {0, 1}
====
