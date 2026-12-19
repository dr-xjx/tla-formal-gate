---- MODULE fail_coarse_fairness ----
CONSTANT Mutation
VARIABLE x
vars == <<x>>
Init == x = 0
Next == x = 0 /\ x' = IF Mutation = "M1" THEN 0 ELSE 1
Done == x = 1 /\ UNCHANGED x
Spec == Init /\ [][Next \/ Done]_vars /\ WF_vars(Next)
SpecBad == Init /\ [][Next]_vars /\ WF_vars(Next)
Prop == <>(x = 1)
====
