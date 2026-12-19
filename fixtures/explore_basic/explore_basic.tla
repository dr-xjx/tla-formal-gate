---- MODULE explore_basic ----
EXTENDS Naturals
VARIABLE x
Init == x \in {0, 1}
Next == x' = (x + 1) % 2
Inv == x \in {0, 1}
====
