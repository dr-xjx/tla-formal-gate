---- MODULE fail_property_as_assumption ----
CONSTANT Mutation
VARIABLE x
vars == <<x>>
Init == x = 0
Step == x = 0 /\ x' = IF Mutation = "M1" THEN 0 ELSE 1
Next == Step
Prop == <>(x = 1)
Spec == Init /\ [][Next]_vars /\ Prop
====
