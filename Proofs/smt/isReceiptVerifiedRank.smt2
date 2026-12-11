; id: isReceiptVerifiedRank
; claim: formal contract and trap-freedom proof for VerificationReceipt.isReceiptVerifiedRank(_:)
; expect: sat unsat unsat
(set-logic QF_BV)
(declare-const |rank| (_ BitVec 64))

; obligation: isReceiptVerifiedRank_non_vacuity (preconditions of `VerificationReceipt.isReceiptVerifiedRank(_:)` are satisfiable (non-vacuous))
(push)
(assert (and (bvsge |rank| (_ bv0 64)) (bvsle |rank| (_ bv2 64))))
(check-sat)
(pop)

; obligation: isReceiptVerifiedRank_ensures_1 (postcondition `implies(result, rank == 0)` holds on all exit paths)
(push)
(assert (and (and (bvsge |rank| (_ bv0 64)) (bvsle |rank| (_ bv2 64))) (not (=> (= |rank| (_ bv0 64)) (= |rank| (_ bv0 64))))))
(check-sat)
(pop)

; obligation: isReceiptVerifiedRank_ensures_2 (postcondition `implies(rank > 0, !result)` holds on all exit paths)
(push)
(assert (and (and (bvsge |rank| (_ bv0 64)) (bvsle |rank| (_ bv2 64))) (not (=> (bvsgt |rank| (_ bv0 64)) (not (= |rank| (_ bv0 64)))))))
(check-sat)
(pop)
