---- MODULE fail_liveness ----
CONSTANT Mutation
VARIABLE x
vars == <<x>>
Init == x = 0
A == x = 0 /\ x' = IF Mutation = "M1" THEN 2 ELSE 1
Next == A
Spec == Init /\ [][Next]_vars
EventuallyOne == <>(x = 1)
====
