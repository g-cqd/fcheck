; id: clampedSymbolicDepth
; claim: formal contract and trap-freedom proof for AemiFormalEngine.clampedSymbolicDepth(_:)
; expect: sat unsat unsat
(set-logic QF_BV)
(declare-const |depth| (_ BitVec 64))

; obligation: clampedSymbolicDepth_non_vacuity (preconditions of `AemiFormalEngine.clampedSymbolicDepth(_:)` are satisfiable (non-vacuous))
(push)
(assert true)
(check-sat)
(pop)

; obligation: clampedSymbolicDepth_ensures_1 (postcondition `result >= 1` holds on all exit paths)
(push)
(assert (or (and (bvslt |depth| (_ bv1 64)) (not (bvsge (_ bv1 64) (_ bv1 64)))) (and (and (not (bvslt |depth| (_ bv1 64))) (bvsgt |depth| (_ bv128 64))) (not (bvsge (_ bv128 64) (_ bv1 64)))) (and (and (not (bvslt |depth| (_ bv1 64))) (not (bvsgt |depth| (_ bv128 64)))) (not (bvsge |depth| (_ bv1 64))))))
(check-sat)
(pop)

; obligation: clampedSymbolicDepth_ensures_2 (postcondition `result <= 128` holds on all exit paths)
(push)
(assert (or (and (bvslt |depth| (_ bv1 64)) (not (bvsle (_ bv1 64) (_ bv128 64)))) (and (and (not (bvslt |depth| (_ bv1 64))) (bvsgt |depth| (_ bv128 64))) (not (bvsle (_ bv128 64) (_ bv128 64)))) (and (and (not (bvslt |depth| (_ bv1 64))) (not (bvsgt |depth| (_ bv128 64)))) (not (bvsle |depth| (_ bv128 64))))))
(check-sat)
(pop)
