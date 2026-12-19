---- MODULE fail_stateless_ref_controlled ----
EXTENDS Naturals
CONSTANT Mutation
VARIABLE a
Init == a \in {0, 1}
Next == UNCHANGED a
Impl(v) == v + 1
Ref(v) == IF Mutation = "M1" THEN Impl(v) + 1 ELSE Impl(v)
Equiv == Impl(a) = Ref(a)
====
