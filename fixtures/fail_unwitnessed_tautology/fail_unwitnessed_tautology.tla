---- MODULE fail_unwitnessed_tautology ----
CONSTANT Mutation
VARIABLE x
vars == <<x>>
Init == x = 0
Step == x = 0 /\ x' = IF Mutation = "M1" THEN 5 ELSE 1
Done == x = 1 /\ UNCHANGED x
Next == Step \/ Done
Spec == Init /\ [][Next]_vars /\ WF_vars(Step)
Inv == x \in {0, 1}
Safe2 == x = x \/ x # x
Live == []<>TRUE
====
