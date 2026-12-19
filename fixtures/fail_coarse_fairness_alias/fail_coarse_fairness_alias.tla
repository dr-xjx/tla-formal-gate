---- MODULE fail_coarse_fairness_alias ----
CONSTANT Mutation
VARIABLE x
vars == <<x>>
Init == x = 0
Step == x = 0 /\ x' = IF Mutation = "M1" THEN 0 ELSE 1
Done == x = 1 /\ UNCHANGED x
Next == Step \/ Done
All == Step \/ Done
Spec == Init /\ [][Next]_vars /\ WF_vars(All)
Prop == <>(x = 1)
====
