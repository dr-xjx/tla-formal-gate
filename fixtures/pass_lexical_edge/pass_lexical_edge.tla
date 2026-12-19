---- MODULE pass_lexical_edge ----
EXTENDS Naturals
CONSTANT Mutation
VARIABLE IOState

(* outer (* inner "quote inside comment" PrintT *) *)
\* line comment with "quote and PrintT
vars == <<IOState>>
Init == IOState = 0
Step ==
  /\ IOState = 0
  /\ IOState' = 1
FaultLoop ==
  /\ IOState = 0
  /\ IOState' = 2
Recover ==
  /\ IOState = 2
  /\ IOState' = 0
Done ==
  /\ IOState = 1
  /\ UNCHANGED IOState
Next ==
  \/ (Mutation # "M1" /\ Step)
  \/ (Mutation = "M1" /\ (FaultLoop \/ Recover))
  \/ Done
Spec == Init /\ [][Next]_vars /\ WF_vars(Step)
LabelCheck == "(* PrintT *)" /= "none"
ProgressProp == <>(IOState = 1)
====
