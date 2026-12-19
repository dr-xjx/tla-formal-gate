---- MODULE fail_mutation_fairness_alias ----
CONSTANT Mutation
VARIABLE x
vars == <<x>>
Init == x = 0
Progress == x = 0 /\ x' = 1
Done == x = 1 /\ UNCHANGED x
FairAction == Mutation # "Unbounded" /\ Progress
Next == Progress \/ Done
Spec == Init /\ [][Next]_vars /\ WF_vars(FairAction)
Live == <>(x = 1)
====
