; id: effectiveWorkers
; claim: formal contract and trap-freedom proof for AemiFormalEngine.effectiveWorkers(requested:)
; expect: sat unsat unsat
(set-logic QF_BV)
(declare-const |requested| (_ BitVec 64))

; obligation: effectiveWorkers_non_vacuity (preconditions of `AemiFormalEngine.effectiveWorkers(requested:)` are satisfiable (non-vacuous))
(push)
(assert true)
(check-sat)
(pop)

; obligation: effectiveWorkers_ensures_1 (postcondition `result >= 1` holds on all exit paths)
(push)
(assert (or (and (bvslt |requested| (_ bv1 64)) (not (bvsge (_ bv1 64) (_ bv1 64)))) (and (and (not (bvslt |requested| (_ bv1 64))) (bvsgt |requested| (_ bv64 64))) (not (bvsge (_ bv64 64) (_ bv1 64)))) (and (and (not (bvslt |requested| (_ bv1 64))) (not (bvsgt |requested| (_ bv64 64)))) (not (bvsge |requested| (_ bv1 64))))))
(check-sat)
(pop)

; obligation: effectiveWorkers_ensures_2 (postcondition `result <= 64` holds on all exit paths)
(push)
(assert (or (and (bvslt |requested| (_ bv1 64)) (not (bvsle (_ bv1 64) (_ bv64 64)))) (and (and (not (bvslt |requested| (_ bv1 64))) (bvsgt |requested| (_ bv64 64))) (not (bvsle (_ bv64 64) (_ bv64 64)))) (and (and (not (bvslt |requested| (_ bv1 64))) (not (bvsgt |requested| (_ bv64 64)))) (not (bvsle |requested| (_ bv64 64))))))
(check-sat)
(pop)
