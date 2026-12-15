; id: receiptStatusRank
; claim: formal contract and trap-freedom proof for VerificationReceipt.receiptStatusRank(hasError:hasWarning:hasSyntaxOnly:)
; expect: sat unsat unsat unsat unsat unsat
(set-logic QF_BV)
(declare-const |hasError| Bool)
(declare-const |hasWarning| Bool)
(declare-const |hasSyntaxOnly| Bool)

; obligation: receiptStatusRank_non_vacuity (preconditions of `VerificationReceipt.receiptStatusRank(hasError:hasWarning:hasSyntaxOnly:)` are satisfiable (non-vacuous))
(push)
(assert true)
(check-sat)
(pop)

; obligation: receiptStatusRank_ensures_1 (postcondition `result >= 0` holds on all exit paths)
(push)
(assert (or (and |hasError| (not (bvsge (_ bv2 64) (_ bv0 64)))) (and (and (not |hasError|) (or |hasWarning| |hasSyntaxOnly|)) (not (bvsge (_ bv1 64) (_ bv0 64)))) (and (and (not |hasError|) (not (or |hasWarning| |hasSyntaxOnly|))) (not (bvsge (_ bv0 64) (_ bv0 64))))))
(check-sat)
(pop)

; obligation: receiptStatusRank_ensures_2 (postcondition `result <= 2` holds on all exit paths)
(push)
(assert (or (and |hasError| (not (bvsle (_ bv2 64) (_ bv2 64)))) (and (and (not |hasError|) (or |hasWarning| |hasSyntaxOnly|)) (not (bvsle (_ bv1 64) (_ bv2 64)))) (and (and (not |hasError|) (not (or |hasWarning| |hasSyntaxOnly|))) (not (bvsle (_ bv0 64) (_ bv2 64))))))
(check-sat)
(pop)

; obligation: receiptStatusRank_ensures_3 (postcondition `implies(hasError, result == 2)` holds on all exit paths)
(push)
(assert (or (and |hasError| (not (=> |hasError| (= (_ bv2 64) (_ bv2 64))))) (and (and (not |hasError|) (or |hasWarning| |hasSyntaxOnly|)) (not (=> |hasError| (= (_ bv1 64) (_ bv2 64))))) (and (and (not |hasError|) (not (or |hasWarning| |hasSyntaxOnly|))) (not (=> |hasError| (= (_ bv0 64) (_ bv2 64)))))))
(check-sat)
(pop)

; obligation: receiptStatusRank_ensures_4 (postcondition `implies(!hasError && (hasWarning || hasSyntaxOnly), result == 1)` holds on all exit paths)
(push)
(assert (or (and |hasError| (not (=> (and (not |hasError|) (or |hasWarning| |hasSyntaxOnly|)) (= (_ bv2 64) (_ bv1 64))))) (and (and (not |hasError|) (or |hasWarning| |hasSyntaxOnly|)) (not (=> (and (not |hasError|) (or |hasWarning| |hasSyntaxOnly|)) (= (_ bv1 64) (_ bv1 64))))) (and (and (not |hasError|) (not (or |hasWarning| |hasSyntaxOnly|))) (not (=> (and (not |hasError|) (or |hasWarning| |hasSyntaxOnly|)) (= (_ bv0 64) (_ bv1 64)))))))
(check-sat)
(pop)

; obligation: receiptStatusRank_ensures_5 (postcondition `implies(!hasError && !hasWarning && !hasSyntaxOnly, result == 0)` holds on all exit paths)
(push)
(assert (or (and |hasError| (not (=> (and (and (not |hasError|) (not |hasWarning|)) (not |hasSyntaxOnly|)) (= (_ bv2 64) (_ bv0 64))))) (and (and (not |hasError|) (or |hasWarning| |hasSyntaxOnly|)) (not (=> (and (and (not |hasError|) (not |hasWarning|)) (not |hasSyntaxOnly|)) (= (_ bv1 64) (_ bv0 64))))) (and (and (not |hasError|) (not (or |hasWarning| |hasSyntaxOnly|))) (not (=> (and (and (not |hasError|) (not |hasWarning|)) (not |hasSyntaxOnly|)) (= (_ bv0 64) (_ bv0 64)))))))
(check-sat)
(pop)
