---- MODULE WorkerPool ----
VARIABLES w1, w2, w3
Init == w1 = 0 /\ w2 = 0 /\ w3 = 0
Step1 == w1 < 2 /\ w1' = w1 + 1 /\ UNCHANGED << w2, w3 >>
Step2 == w2 < 2 /\ w2' = w2 + 1 /\ UNCHANGED << w1, w3 >>
Step3 == w3 < 2 /\ w3' = w3 + 1 /\ UNCHANGED << w1, w2 >>
Next == Step1 \/ Step2 \/ Step3
Safe == w1 >= 0 /\ w1 <= 2 /\ w2 >= 0 /\ w2 <= 2 /\ w3 >= 0 /\ w3 <= 2
====
