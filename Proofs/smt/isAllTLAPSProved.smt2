; id: isAllTLAPSProved
; claim: formal contract and trap-freedom proof for AemiFormalEngine.isAllTLAPSProved(total:proved:omitted:failed:)
; expect: sat unsat unsat
(set-logic QF_BV)
(declare-const |total| (_ BitVec 64))
(declare-const |proved| (_ BitVec 64))
(declare-const |omitted| (_ BitVec 64))
(declare-const |failed| (_ BitVec 64))

; obligation: isAllTLAPSProved_non_vacuity (preconditions of `AemiFormalEngine.isAllTLAPSProved(total:proved:omitted:failed:)` are satisfiable (non-vacuous))
(push)
(assert (and (bvsge |total| (_ bv0 64)) (bvsge |proved| (_ bv0 64)) (bvsge |omitted| (_ bv0 64)) (bvsge |failed| (_ bv0 64))))
(check-sat)
(pop)

; obligation: isAllTLAPSProved_ensures_1 (postcondition `implies(result, total > 0 && proved == total && omitted == 0 && failed == 0)` holds on all exit paths)
(push)
(assert (and (and (bvsge |total| (_ bv0 64)) (bvsge |proved| (_ bv0 64)) (bvsge |omitted| (_ bv0 64)) (bvsge |failed| (_ bv0 64))) (not (=> (and (and (and (bvsgt |total| (_ bv0 64)) (= |proved| |total|)) (= |omitted| (_ bv0 64))) (= |failed| (_ bv0 64))) (and (and (and (bvsgt |total| (_ bv0 64)) (= |proved| |total|)) (= |omitted| (_ bv0 64))) (= |failed| (_ bv0 64)))))))
(check-sat)
(pop)

; obligation: isAllTLAPSProved_ensures_2 (postcondition `implies(omitted > 0 || failed > 0, !result)` holds on all exit paths)
(push)
(assert (and (and (bvsge |total| (_ bv0 64)) (bvsge |proved| (_ bv0 64)) (bvsge |omitted| (_ bv0 64)) (bvsge |failed| (_ bv0 64))) (not (=> (or (bvsgt |omitted| (_ bv0 64)) (bvsgt |failed| (_ bv0 64))) (not (and (and (and (bvsgt |total| (_ bv0 64)) (= |proved| |total|)) (= |omitted| (_ bv0 64))) (= |failed| (_ bv0 64))))))))
(check-sat)
(pop)
