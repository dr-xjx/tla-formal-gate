---- MODULE fail_string_backslash_bypass ----
EXTENDS TLC
CONSTANT Mutation
VARIABLE s
Init == s = "a"
Next == s' = IF Mutation = "M1" THEN "c" ELSE s
Inv == (s = "a\") /\ PrintT(TRUE) /\ (s = "b")
====
