---- MODULE ReceiptInductive ----
VARIABLES errs, rank

Init == errs = 0 /\ rank = 0
Next == (errs < 10 /\ errs' = errs + 1 /\ rank' = 2) \/ (errs = 0 /\ errs' = 0 /\ rank' = 0)
Safe == (errs >= 0 /\ errs <= 10) /\ (errs = 0 => rank = 0) /\ (errs > 0 => rank = 2)

THEOREM ReceiptMonotonic == (Init => Safe) /\ ((Safe /\ Next) => ((errs' >= 0 /\ errs' <= 10) /\ (errs' = 0 => rank' = 0) /\ (errs' > 0 => rank' = 2)))
PROOF
  <1>1. Init => Safe BY DEF Init, Safe
  <1>2. (Safe /\ Next) => ((errs' >= 0 /\ errs' <= 10) /\ (errs' = 0 => rank' = 0) /\ (errs' > 0 => rank' = 2)) BY DEF Safe, Next
  <1>3. QED BY <1>1, <1>2
====
