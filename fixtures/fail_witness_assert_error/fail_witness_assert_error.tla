---- MODULE fail_witness_assert_error ----
EXTENDS TLC
CONSTANT Mutation
VARIABLE x
Init == x \in {0, 1}
Next == (IF Mutation = "M1" THEN Assert(FALSE, "mutant boom") ELSE TRUE) /\ x' = x
Inv == x \in {0, 1}
====
