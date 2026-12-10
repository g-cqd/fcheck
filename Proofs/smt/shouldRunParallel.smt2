; id: shouldRunParallel
; claim: formal contract and trap-freedom proof for AemiFormalEngine.shouldRunParallel(workers:declarationCount:)
; expect: sat unsat
(set-logic QF_BV)
(declare-const |workers| (_ BitVec 64))
(declare-const |declarationCount| (_ BitVec 64))

; obligation: shouldRunParallel_non_vacuity (preconditions of `AemiFormalEngine.shouldRunParallel(workers:declarationCount:)` are satisfiable (non-vacuous))
(push)
(assert (and (bvsge |workers| (_ bv1 64)) (bvsge |declarationCount| (_ bv0 64))))
(check-sat)
(pop)

; obligation: shouldRunParallel_ensures_1 (postcondition `implies(result, workers > 1 && declarationCount >= 64)` holds on all exit paths)
(push)
(assert (and (and (bvsge |workers| (_ bv1 64)) (bvsge |declarationCount| (_ bv0 64))) (not (=> (and (bvsgt |workers| (_ bv1 64)) (bvsge |declarationCount| (_ bv64 64))) (and (bvsgt |workers| (_ bv1 64)) (bvsge |declarationCount| (_ bv64 64)))))))
(check-sat)
(pop)
